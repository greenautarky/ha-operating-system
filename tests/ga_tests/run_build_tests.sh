#!/bin/bash
# Build-time test runner — verifies build output tree after ga_build.sh
# Usage: run_build_tests.sh <output_dir>
#   e.g.: run_build_tests.sh /build/ga_output
#
# Exit code: number of failures (0 = all pass)
set -u

OUT="${1:?Usage: $0 <output_dir>}"
TARGET="${OUT}/target"

pass=0 fail=0 skip=0

# Where the GA layer and upstream HAOS live (the one path map, WP0).
_RBT_ROOT="${SRC:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
# shellcheck source=../../scripts/lib/tree-paths.sh
. "${_RBT_ROOT}/scripts/lib/tree-paths.sh"

GREEN='\033[0;32m' RED='\033[0;31m' YELLOW='\033[0;33m' RESET='\033[0m'
[[ -t 1 ]] || { GREEN=''; RED=''; YELLOW=''; RESET=''; }

_pass() { echo -e "${GREEN}  PASS${RESET}  $1"; pass=$((pass+1)); }
_skip() { echo -e "${YELLOW}  SKIP${RESET}  $1 ($2)"; skip=$((skip+1)); }

# Per-board skips. A check that judges something only one board has (an iHost
# device tree, the OpenStick helper) must not fail the other board's build, and
# must not be silently dropped either. The table is tests/ga_tests/build_board_skips.tsv:
#   board <TAB> condition <TAB> message glob <TAB> reason
# A FAIL whose message matches a row of THIS board (GA_BOARD, exported by
# ga_build.sh; a standalone run is the iHost) and whose condition holds is
# reported as SKIP with the stated reason, and every such skip is listed again
# at the end. A PASS is never touched. A row without a reason, an unknown
# condition or a missing table skips nothing (fail closed);
# tests/gates/build_board_skips/selftest.sh holds the table to this script.
#   conditions:  -             always (the check is about hardware the board lacks)
#                core-skipped  the board's external.mk declares it bakes no Core image
#                no-addons     the board's external.mk names no add-on image list
_RBT_BOARD="${GA_BOARD:-ihost}"
_RBT_SKIP_TABLE="${GA_BUILD_BOARD_SKIPS:-$(dirname "${BASH_SOURCE[0]}")/build_board_skips.tsv}"
_RBT_BOARD_MK="${_RBT_ROOT}/$(ga_board_var BOARD_DIR "$_RBT_BOARD" 2>/dev/null || echo __no_such_board__)/external.mk"
_RBT_BOARD_SKIPPED=()
# The board's CPU arch for the GA Core image name (VER-05), read from its defconfig;
# armv7 when it cannot be read (the iHost's value, the pre-existing behaviour).
_RBT_DEFCONFIG="${_RBT_ROOT}/$(ga_board_var DEFCONFIG "$_RBT_BOARD" 2>/dev/null || echo __no_such_board__)"
_RBT_ARCH="$(sed -n 's/^BR2_PACKAGE_HASSIO_ARCH="\([a-z0-9]*\)"$/\1/p' "$_RBT_DEFCONFIG" 2>/dev/null | head -n 1)"
_RBT_ARCH="${_RBT_ARCH:-armv7}"
# The board's HA machine (the key of version.json "homeassistant", {machine} in image refs), likewise;
# tinker = the iHost's value, the pre-existing behaviour.
_RBT_MACHINE="$(sed -n 's/^BR2_PACKAGE_HASSIO_MACHINE="\([A-Za-z0-9_-]*\)"$/\1/p' "$_RBT_DEFCONFIG" 2>/dev/null | head -n 1)"
_RBT_MACHINE="${_RBT_MACHINE:-tinker}"
# skopeo platform flags for that arch (armv7 = the pre-existing iHost value, unchanged).
case "$_RBT_ARCH" in
  aarch64) _RBT_SKOPEO_ARCH="--override-arch arm64" ;;
  *)       _RBT_SKOPEO_ARCH="--override-arch arm --override-variant v7" ;;
esac
# The board's add-on pin file: the iHost reads the shared GA-layer file (unchanged);
# any other board reads its own (its set differs: arch, no ga_ihosthardwarecontrol).
_RBT_PINS_REL=""
[[ "$_RBT_BOARD" == ihost ]] || _RBT_PINS_REL="$(ga_board_var ADDON_PINS "$_RBT_BOARD" 2>/dev/null || true)"
# core_tag_ok TAG CHANNEL RELEASE -- BLD Core tag rule. A pinned calver; a `-dev` suffix
# is refused on every channel (the Supervisor cannot parse it, Odoo #1985)
# (same rule as core_tag_valid in scripts/ga_build.sh, which
# tests/gates/core_tag_rule/selftest.sh holds to this copy). `latest` is not accepted here.
core_tag_ok() {
  local tag="$1" channel="$2" release="$3"
  [[ "$tag" =~ -dev$ ]] && return 1
  [[ "$tag" =~ ^[0-9]{4}\.[0-9]+\.[0-9]+(\.[0-9]+)?$ ]]
}
_rbt_cond() {
  case "$1" in
    -) return 0 ;;
    core-skipped) sed -n 's/^GA_HASSIO_SKIP_IMAGES[[:space:]]*=[[:space:]]*//p' "$_RBT_BOARD_MK" 2>/dev/null | grep -qw core ;;
    no-addons) [[ -r "$_RBT_BOARD_MK" ]] && ! grep -q '^HASSIO_ADDON_IMAGES_JSON' "$_RBT_BOARD_MK" ;;
    *) return 1 ;;
  esac
}
_rbt_skip_reason() {  # <fail message> -> the reason on stdout, rc 0 when this board skips it
  local _b _c _g _why
  [[ -r "$_RBT_SKIP_TABLE" ]] || return 1
  while IFS=$'\t' read -r _b _c _g _why; do
    [[ -z "$_b" || "$_b" == \#* || -z "$_why" ]] && continue
    [[ "$_b" == "$_RBT_BOARD" ]] || continue
    # shellcheck disable=SC2053  # the glob is the point
    [[ "$1" == $_g ]] || continue
    _rbt_cond "$_c" || continue
    printf '%s' "$_why"; return 0
  done < "$_RBT_SKIP_TABLE"
  return 1
}
_fail() {
  local _why
  if _why="$(_rbt_skip_reason "$1")"; then
    _skip "${1%%:*}" "not applicable to board ${_RBT_BOARD}: ${_why}"
    _RBT_BOARD_SKIPPED+=("${1%%:*}")
  else
    echo -e "${RED}  FAIL${RESET}  $1"; fail=$((fail+1))
  fi
}

# _missing_in_image ID WHAT -- an artefact the image must carry is absent:
# FAIL when there is a rootfs to look in, SKIP in a source-only run (no target/).
_missing_in_image() {
  if [[ -d "${TARGET}/usr" ]]; then _fail "$1: $2"; else _skip "$1" "source-only run (no target/ under $OUT)"; fi
}

echo ""
echo "=== Build-time verification tests ==="
echo "  Output: $OUT"
echo ""

# =========================================================================
# Config files on rootfs
# =========================================================================
echo "--- Config files ---"

# CFG-01: telegraf.conf exists
[[ -f "${TARGET}/etc/telegraf/telegraf.conf" ]] \
  && _pass "CFG-01: telegraf.conf exists on rootfs" \
  || _fail "CFG-01: telegraf.conf missing"

# CFG-02: telegraf.conf has device_label
grep -q 'device_label' "${TARGET}/etc/telegraf/telegraf.conf" 2>/dev/null \
  && _pass "CFG-02: telegraf.conf has device_label tag" \
  || _fail "CFG-02: telegraf.conf missing device_label"

# CFG-03: telegraf.conf has uuid
grep -q 'uuid' "${TARGET}/etc/telegraf/telegraf.conf" 2>/dev/null \
  && _pass "CFG-03: telegraf.conf has uuid tag" \
  || _fail "CFG-03: telegraf.conf missing uuid"

# CFG-06: telegraf.service has safe default
grep -q 'DEVICE_LABEL' "${TARGET}/etc/systemd/system/telegraf.service" 2>/dev/null \
  && _pass "CFG-06: telegraf.service has DEVICE_LABEL" \
  || _fail "CFG-06: telegraf.service missing DEVICE_LABEL"

# CFG-04: telegraf.conf has wireless input
grep -q '\[\[inputs.wireless\]\]' "${TARGET}/etc/telegraf/telegraf.conf" 2>/dev/null \
  && _pass "CFG-04: telegraf.conf has WiFi signal input (inputs.wireless)" \
  || _fail "CFG-04: telegraf.conf missing inputs.wireless"

# CFG-05: telegraf.conf monitors wlan0
grep -q 'wlan0' "${TARGET}/etc/telegraf/telegraf.conf" 2>/dev/null \
  && _pass "CFG-05: telegraf.conf monitors wlan0 interface" \
  || _fail "CFG-05: telegraf.conf missing wlan0 in net interfaces"

# --- Edge-buffered telemetry (TELEMETRY-DATA-FLOW.md) ---
TG_CONF="${TARGET}/etc/telegraf/telegraf.conf"

# CFG-20: durable disk store-and-forward buffer enabled
grep -q 'buffer_strategy *= *"disk_write_through"' "$TG_CONF" 2>/dev/null \
  && _pass "CFG-20: telegraf disk buffer (buffer_strategy=disk_write_through)" \
  || _fail "CFG-20: telegraf disk buffer not enabled"

# CFG-20b: the disk buffer does not fsync per metric (Odoo #1224) — the ACTIVE
# setting, not a comment.
grep -qE '^[[:space:]]*buffer_disk_sync[[:space:]]*=[[:space:]]*false' "$TG_CONF" 2>/dev/null \
  && _pass "CFG-20b: telegraf disk buffer without per-metric fsync (buffer_disk_sync = false)" \
  || _fail "CFG-20b: buffer_disk_sync = false missing — the disk buffer fsyncs on every metric"

# CFG-21: buffer_directory is under /mnt/data (NOT /tmp = 15 MB zram)
grep -qE 'buffer_directory *= *"/mnt/data/telegraf/buffer"' "$TG_CONF" 2>/dev/null \
  && _pass "CFG-21: buffer_directory under /mnt/data" \
  || _fail "CFG-21: buffer_directory missing or not under /mnt/data"

# CFG-22: SD-friendly flush (300s, batched WAL writes)
grep -qE 'flush_interval *= *"300s"' "$TG_CONF" 2>/dev/null \
  && _pass "CFG-22: SD-friendly flush_interval=300s" \
  || _fail "CFG-22: flush_interval not 300s (SD-wear)"

# CFG-23: cpu temperature input
grep -q '\[\[inputs.temp\]\]' "$TG_CONF" 2>/dev/null \
  && _pass "CFG-23: telegraf has cpu temperature input (inputs.temp)" \
  || _fail "CFG-23: telegraf missing inputs.temp"

# CFG-24/25: the add-on -> host metric bridge.
#
# Both used to grep the whole file for the literal `ga-network.influx`. #346
# replaced that single hardcoded filename with a drop-in DIRECTORY, because
# ga_heating writes a second file there and hardcoding the first meant the
# second was collected by nothing — a metric that never arrives looks exactly
# like a healthy fleet.
#
# That left the pair in the two worst states a check can be in:
#   CFG-25 went RED for holding on to a form the code deliberately left, and
#   CFG-24 stayed GREEN by matching the word inside the new COMMENT. It was
#   asserting nothing at all, and nothing would ever have told us.
#
# So both now read the ACTIVE `files = [...]` setting instead of grepping the
# document. Fourth instance of the stale-expectation class after CFG-04/05/10
# (#325) — that sweep fixed three of four.
_tg_files="$(grep -E '^[[:space:]]*files[[:space:]]*=' "$TG_CONF" 2>/dev/null | head -1)"

if [[ -z "$_tg_files" ]]; then
  _fail "CFG-24: telegraf has no active 'files =' input setting (a commented-out one does not collect)"
elif grep -q '\[\[inputs.file\]\]' "$TG_CONF" 2>/dev/null; then
  _pass "CFG-24: telegraf has an active file input: ${_tg_files##*=}"
else
  _fail "CFG-24: 'files =' is set but there is no [[inputs.file]] section to use it"
fi

# CFG-25: it must point at the root-only staging copy of the /share bridge
# (ga-telegraf-share-stage fills it from the host view of /share), AND it must be a
# DIRECTORY pattern. A single filename is what #346 removed, so this asserts the
# property that change established rather than the string it happened to use.
if [[ -z "$_tg_files" ]]; then
  _fail "CFG-25: no 'files =' setting to check"
elif [[ "$_tg_files" != *"/run/ga-telegraf-share/"* ]]; then
  _fail "CFG-25: file input is not the root-only staging copy of the /share bridge: ${_tg_files##*=}"
elif [[ "$_tg_files" != *"*"* ]]; then
  _fail "CFG-25: file input names ONE file instead of the drop directory — a second writer would be collected by nothing: ${_tg_files##*=}"
else
  _pass "CFG-25: file input is the /share drop DIRECTORY, not one hardcoded name"
fi

# CFG-26: the buffer dir is created before telegraf starts.
# Since the systemd-${braced} fix (Odoo #519) the env/dir setup lives in
# /usr/libexec/ga-telegraf-env, NOT in inline unit shell — assert the BEHAVIOUR
# where it now lives (the unit itself must stay shell-free, see CFG-48).
TG_ENV_SH="${TARGET}/usr/libexec/ga-telegraf-env"
# The script may name the dir through TG_DIR (default /mnt/data/telegraf, overridable for
# tests) since #729; accept the literal path or "$TG_DIR/buffer" — but then TG_DIR must
# default to /mnt/data/telegraf, so the assertion stays as strict as before.
{ grep -qE 'mkdir .*-p .*/mnt/data/telegraf/buffer' "$TG_ENV_SH" 2>/dev/null \
  || { grep -qE 'mkdir .*-p .*"?\$\{?TG_DIR\}?/buffer' "$TG_ENV_SH" 2>/dev/null \
       && grep -qE '^TG_DIR="\$\{GA_TELEGRAF_DIR:-/mnt/data/telegraf\}"' "$TG_ENV_SH" 2>/dev/null; }; } \
  && _pass "CFG-26: ga-telegraf-env creates the buffer dir" \
  || _fail "CFG-26: ga-telegraf-env missing buffer-dir mkdir"

# CFG-50: telegraf is a reduced build (TELEGRAF_GA_PLUGINS); a runtime
# override.conf is checked against it at start and a reject is logged at err.
# The check must ship executable and run as a NON-blocking ExecStartPre ("-").
# Its behaviour is tested in scripts/telegraf-config-guard-ci.sh (section 3).
[[ -x "${TARGET}/usr/libexec/ga-telegraf-override-check" ]] \
  && grep -qxF 'ExecStartPre=-/usr/libexec/ga-telegraf-override-check' "${TARGET}/etc/systemd/system/telegraf.service" 2>/dev/null \
  && _pass "CFG-50: telegraf.service runs ga-telegraf-override-check (non-blocking)" \
  || _fail "CFG-50: ga-telegraf-override-check missing, not executable, or not a non-blocking ExecStartPre of telegraf.service"

# CFG-27: tmpfiles.d declares the buffer dir (create-only, no destructive clean)
TG_TMPFILES="${TARGET}/usr/lib/tmpfiles.d/ga-telegraf-buffer.conf"
[[ -f "$TG_TMPFILES" ]] \
  && grep -q '/mnt/data/telegraf/buffer' "$TG_TMPFILES" 2>/dev/null \
  && _pass "CFG-27: tmpfiles.d declares telegraf buffer dir" \
  || _fail "CFG-27: tmpfiles.d buffer entry missing"

# CFG-28: the per-device InfluxDB cred (ADR-0002) is read + written to the env.
# Lives in the env script since Odoo #519; the unit only calls it.
TG_SVC="${TARGET}/etc/systemd/system/telegraf.service"
grep -q 'ga-fleet-influx.yaml' "$TG_ENV_SH" 2>/dev/null \
  && grep -q 'INFLUX_PASSWORD=' "$TG_ENV_SH" 2>/dev/null \
  && grep -q 'ExecStartPre=/usr/libexec/ga-telegraf-env' "$TG_SVC" 2>/dev/null \
  && _pass "CFG-28: ga-telegraf-env reads the per-device InfluxDB cred (and the unit calls it)" \
  || _fail "CFG-28: per-device InfluxDB cred reader missing or not wired into telegraf.service"

# CFG-28b: the influx cred is read from the addon-PRIVATE /data sidecar, not only
# the legacy /share view that any share:rw addon can read (Vuln-8).
# Strict (Odoo #1610 review): the BODY of find_influx_cred must take its root from the
# resolver (ga_data_root, falling back to the unresolvable path) via gm_dir and read
# "$(gm_dir)/$CRED_NAME" from the PINNED ga_manager slug (no glob over *_ga_manager: the
# script runs as root, #1220); CRED_NAME is the sidecar; the resolver is sourced from its
# fixed path; and no hard-coded supervisor/addons|apps path is left.
_fic_body="$(sed -n '/^find_influx_cred()/,/^}/p' "$TG_ENV_SH" 2>/dev/null)"
_gmd_body="$(sed -n '/^gm_dir()/,/^}/p' "$TG_ENV_SH" 2>/dev/null)"
grep -qx 'CRED_NAME=ga-fleet-influx.yaml' "$TG_ENV_SH" 2>/dev/null \
  && grep -qx 'GM_SLUG=99f1cad4_ga_manager' "$TG_ENV_SH" 2>/dev/null \
  && grep -qx '\. "\${GA_DATA_ROOT_LIB:-/usr/libexec/ga-data-root.sh}"' "$TG_ENV_SH" 2>/dev/null \
  && grep -qxF '    _gr=$(ga_data_root 2>/dev/null) || _gr=$GA_DATA_ROOT_UNRESOLVED' <<<"$_gmd_body" \
  && grep -qxF '    printf '"'"'%s/%s'"'"' "$_gr" "$GM_SLUG"' <<<"$_gmd_body" \
  && grep -qxF '    c="$(gm_dir)/$CRED_NAME"' <<<"$_fic_body" \
  && ! grep -v '^[[:space:]]*#' "$TG_ENV_SH" 2>/dev/null | grep -qE 'supervisor/(addons|apps)' \
  && _pass "CFG-28b: ga-telegraf-env prefers the /data influx sidecar (off /share)" \
  || _fail "CFG-28b: ga-telegraf-env still reads the influx cred only from /share (Vuln-8)"

# CFG-29: telegraf.conf uses ${INFLUX_USER} (not a hardcoded shared user)
if grep -qF 'username = "${INFLUX_USER}"' "$TG_CONF" 2>/dev/null && ! grep -qF 'username = "device_writer"' "$TG_CONF" 2>/dev/null; then
  _pass "CFG-29: telegraf.conf uses per-device \${INFLUX_USER}"
else
  _fail "CFG-29: telegraf.conf still hardcodes the influx username"
fi

# CFG-31: NO shared influx password baked into telegraf.conf (ADR-0003 Step 2).
# 87-influx-password.sh used to sed-replace ${INFLUX_PASSWORD} with the shared
# device_writer secret at build time; with it deleted the literal placeholder
# must survive the build (telegraf resolves it from the systemd env at runtime).
if grep -qF 'password = "${INFLUX_PASSWORD}"' "$TG_CONF" 2>/dev/null; then
  _pass "CFG-31: telegraf.conf has no baked influx password (\${INFLUX_PASSWORD} literal intact)"
else
  _fail "CFG-31: telegraf.conf \${INFLUX_PASSWORD} placeholder replaced — a shared password got baked in"
fi

# CFG-07: fluent-bit.conf exists
[[ -f "${TARGET}/etc/fluent-bit/fluent-bit.conf" ]] \
  && _pass "CFG-07: fluent-bit.conf exists on rootfs" \
  || _fail "CFG-07: fluent-bit.conf missing"

# CFG-08: fluent-bit.conf has device_label in record_modifier
grep -q 'device_label' "${TARGET}/etc/fluent-bit/fluent-bit.conf" 2>/dev/null \
  && _pass "CFG-08: fluent-bit.conf has device_label" \
  || _fail "CFG-08: fluent-bit.conf missing device_label"

# CFG-11: fluent-bit.service has safe default
FB_SVC="${TARGET}/usr/lib/systemd/system/fluent-bit.service"
grep -q 'DEVICE_LABEL' "$FB_SVC" 2>/dev/null \
  && _pass "CFG-11: fluent-bit.service has DEVICE_LABEL" \
  || _fail "CFG-11: fluent-bit.service missing DEVICE_LABEL"

# FB-PLUG-01: the fluent-bit binary in the image is the MINIMAL build: it has
# every plugin in FLUENT_BIT_GA_PLUGINS (buildroot-external/.../fluent-bit-config.mk)
# and neither Forward plugin. The Forward output has an upstream advisory with no
# patched version, so its code must not ship; a missing plugin makes fluent-bit
# refuse the whole config. Reads the installed binary, not the build log. The
# expected list comes from the .mk, never from the binary.
_fbp_guard="${SRC:-$(cd "$(dirname "$0")/../.." && pwd)}/scripts/fluent-bit-plugin-guard.sh"
if [[ ! -x "$_fbp_guard" ]]; then
  _fail "FB-PLUG-01: plugin guard missing at $_fbp_guard -- the check cannot run"
elif [[ ! -f "${TARGET}/usr/bin/fluent-bit" ]]; then
  _fail "FB-PLUG-01: ${TARGET}/usr/bin/fluent-bit missing"
elif _fbp_out="$("$_fbp_guard" --binary "${TARGET}/usr/bin/fluent-bit" 2>&1)"; then
  _pass "FB-PLUG-01: fluent-bit has exactly the GA plugin set, no Forward plugin ($(printf '%s' "$_fbp_out" | head -1))"
else
  _fail "FB-PLUG-01: fluent-bit plugin set is wrong: $(printf '%s' "$_fbp_out" | tr '\n' ' ')"
fi

# Phase 7 scaffold — network-details config ships to the rootfs (NOT
# wired into the main fluent-bit.conf yet — that's the activation step
# when concrete LTE dongle backends ship in Phase 3.x).
NETDETAILS_CONF="${TARGET}/etc/fluent-bit/network-details.conf"

# CFG-17: file present
[[ -f "$NETDETAILS_CONF" ]] \
  && _pass "CFG-17: network-details.conf shipped to rootfs (Phase 7 scaffold)" \
  || _fail "CFG-17: network-details.conf missing from rootfs"

# CFG-18: scaffold polls ga_manager's /network/details endpoint
grep -q "network/details" "$NETDETAILS_CONF" 2>/dev/null \
  && _pass "CFG-18: network-details.conf polls /network/details" \
  || _fail "CFG-18: network-details.conf has wrong endpoint"

# CFG-19: scaffold filters out available=false (= no Loki noise pre-Phase-3.x)
grep -q "available true" "$NETDETAILS_CONF" 2>/dev/null \
  && _pass "CFG-19: network-details.conf filters available=true only" \
  || _fail "CFG-19: network-details.conf missing 'available true' filter"

# CFG-42..46: Loki auth must be asserted on the config each unit ACTUALLY LOADS.
#
# History (2026-07-10): CFG-42/43 used to assert on network-details.conf — while
# CFG-20 below simultaneously asserted that same file is NOT included by any
# config. A scaffold nobody loads was verified green, and the real tier-0 output
# (fluent-bit-tier0.conf, shipped by the ga-telemetry-config OCI overlay) went to
# production with `Port 3100` hard-coded and no credentials at all. tier-0 is the
# only fluent-bit on a consent-less device, so `auth_enabled: true` would have
# blacked out most of the fleet.
#
# So: derive the config set from each unit's ExecStart `-c` flag, and fail loudly
# on any shipped config carrying a loki OUTPUT that no unit loads and that is not
# an explicitly declared scaffold.

# Configs that legitimately ship without being loaded by anything.
_LOKI_SCAFFOLDS=("network-details.conf" "fluent-bit-debug.conf")

_fb_units=()
for _u in "${TARGET}"/usr/lib/systemd/system/fluent-bit*.service \
          "${TARGET}"/etc/systemd/system/fluent-bit*.service; do
  [[ -f "$_u" ]] || continue
  [[ "$_u" == */multi-user.target.wants/* ]] && continue
  _fb_units+=("$_u")
done

# The loki [OUTPUT] block of a fluent-bit config, or empty.
_loki_block() {
  awk '
    /^[[:space:]]*\[/ {
        if (isloki) { printf "%s", buf; exit }
        inblk = ($0 ~ /\[OUTPUT\]/); buf = ""; isloki = 0; next
    }
    inblk { buf = buf $0 "\n"; if ($1 == "Name" && $2 == "loki") isloki = 1 }
    END { if (isloki) printf "%s", buf }
  ' "$1" 2>/dev/null
}

# Configs under /etc/fluent-bit referenced by a `-c` flag in this unit.
_configs_of_unit() {
  grep -E '^Exec(Start|StartPre)=' "$1" 2>/dev/null \
    | grep -oE -- '-c[[:space:]]+/etc/fluent-bit/[A-Za-z0-9._-]+' \
    | awk '{print $2}' | sort -u
}

_loaded_confs=()
for _u in "${_fb_units[@]}"; do
  while read -r _c; do
    [[ -n "$_c" ]] && _loaded_confs+=("${_c##*/}")
  done < <(_configs_of_unit "$_u")
done

# A loaded config's @INCLUDEs are loaded too. fluent-bit-tier0.service loads
# fluent-bit-tier0-os.conf, which @INCLUDEs the component's fluent-bit-tier0.conf
# — and THAT file carries the Loki OUTPUT CFG-42/43 must check. Without this the
# real output would drop out of CFG-42 (no loki block in the entry file, so it
# is skipped) and CFG-46 would call it unloaded. One level is all that ships.
for _name in "${_loaded_confs[@]}"; do
  while read -r _inc; do
    [[ -n "$_inc" ]] && _loaded_confs+=("${_inc##*/}")
  done < <(sed -n 's/^@INCLUDE[[:space:]]\{1,\}//p' "${TARGET}/etc/fluent-bit/${_name}" 2>/dev/null)
done

# CFG-42b: every unit reaches a loki OUTPUT through what it loads (+ includes).
# CFG-42 below skips a config without a loki block, so a unit whose output moved
# into an include nobody follows would leave CFG-42 green over nothing.
_cfg42b_bad=""
for _u in "${_fb_units[@]}"; do
  _found=0
  while read -r _c; do
    [[ -n "$_c" ]] || continue
    _f="${TARGET}/etc/fluent-bit/${_c##*/}"
    [[ -n "$(_loki_block "$_f")" ]] && _found=1
    while read -r _inc; do
      [[ -n "$_inc" && -n "$(_loki_block "${TARGET}/etc/fluent-bit/${_inc##*/}")" ]] && _found=1
    done < <(sed -n 's/^@INCLUDE[[:space:]]\{1,\}//p' "$_f" 2>/dev/null)
  done < <(_configs_of_unit "$_u")
  [[ "$_found" = 1 ]] || _cfg42b_bad+=" ${_u##*/}"
done
[[ -z "$_cfg42b_bad" ]] \
  && _pass "CFG-42b: every fluent-bit unit reaches a loki OUTPUT through its config or an @INCLUDE" \
  || _fail "CFG-42b: no loki OUTPUT reachable from:${_cfg42b_bad}"

if [[ ${#_fb_units[@]} -gt 0 && ${#_loaded_confs[@]} -gt 0 ]]; then
  _pass "CFG-42a: discovered ${#_fb_units[@]} fluent-bit unit(s) loading ${#_loaded_confs[@]} config(s)"
else
  _fail "CFG-42a: could not resolve which config any fluent-bit unit loads"
fi

# CFG-42: every LOADED config's loki OUTPUT takes endpoint + creds from the env.
_cfg42_bad=""
for _name in "${_loaded_confs[@]}"; do
  _f="${TARGET}/etc/fluent-bit/${_name}"
  [[ -f "$_f" ]] || continue
  _blk="$(_loki_block "$_f")"
  [[ -n "$_blk" ]] || continue
  for _key in Host Port http_user http_passwd tenant_id; do
    _val="$(printf '%s' "$_blk" | awk -v k="$_key" '$1==k {print $2; exit}')"
    if [[ -z "$_val" || "$_val" != '${'* ]]; then
      _cfg42_bad+=" ${_name}:${_key}=${_val:-MISSING}"
    fi
  done
done
if [[ -z "$_cfg42_bad" ]]; then
  _pass "CFG-42: every loaded fluent-bit config takes Loki endpoint+creds from the env"
else
  _fail "CFG-42: loaded config has literal Loki endpoint/cred (silently dropped once Loki enforces auth):${_cfg42_bad}"
fi

# CFG-43: no loaded config pins a shared static tenant (that is not isolation).
_cfg43_bad=""
for _name in "${_loaded_confs[@]}"; do
  _f="${TARGET}/etc/fluent-bit/${_name}"
  [[ -f "$_f" ]] || continue
  if _loki_block "$_f" | grep -qiE '^[[:space:]]*tenant_id[[:space:]]+[^$[:space:]]'; then
    _cfg43_bad+=" ${_name}"
  fi
done
[[ -z "$_cfg43_bad" ]] \
  && _pass "CFG-43: no loaded config pins a static Loki tenant" \
  || _fail "CFG-43: static Loki tenant in loaded config(s):${_cfg43_bad}"

# CFG-44: no ${braced} vars in any Exec* line — systemd expands them ITSELF,
# before /bin/sh sees them, so they silently become empty strings.
_cfg44_bad=""
for _u in "${_fb_units[@]}"; do
  grep -E '^Exec' "$_u" | grep -q '\${' && _cfg44_bad+=" ${_u##*/}"
done
[[ -z "$_cfg44_bad" ]] \
  && _pass "CFG-44: no \${braced} vars in fluent-bit unit Exec* lines (systemd would eat them)" \
  || _fail "CFG-44: \${braced} var in Exec* line — systemd expands it to empty:${_cfg44_bad}"

# CFG-45: the shared env builder is installed, executable and sh-syntax-valid.
_FB_ENV="${TARGET}/usr/libexec/ga-fluent-bit-env"
if [[ -x "$_FB_ENV" ]] && sh -n "$_FB_ENV" 2>/dev/null; then
  _pass "CFG-45: /usr/libexec/ga-fluent-bit-env installed, executable, sh-syntax-valid"
else
  _fail "CFG-45: /usr/libexec/ga-fluent-bit-env missing, not executable, or has a syntax error"
fi

# CFG-46: a config with a loki OUTPUT that no unit loads is a lie waiting to be
# 'fixed'. It must be an explicitly declared scaffold.
_cfg46_bad=""
for _f in "${TARGET}"/etc/fluent-bit/*.conf; do
  [[ -f "$_f" ]] || continue
  _name="${_f##*/}"
  [[ -z "$(_loki_block "$_f")" ]] && continue
  printf '%s\n' "${_loaded_confs[@]}" | grep -qx "$_name" && continue
  printf '%s\n' "${_LOKI_SCAFFOLDS[@]}" | grep -qx "$_name" && continue
  _cfg46_bad+=" ${_name}"
done
[[ -z "$_cfg46_bad" ]] \
  && _pass "CFG-46: every shipped config with a loki OUTPUT is either loaded or a declared scaffold" \
  || _fail "CFG-46: config has a loki OUTPUT but no unit loads it and it is not a declared scaffold:${_cfg46_bad}"

# CFG-20: NOT YET included from main config (= scaffold-only until Phase 7 ships)
if grep -q '@INCLUDE network-details.conf' "${TARGET}/etc/fluent-bit/fluent-bit.conf" 2>/dev/null; then
    _fail "CFG-20: fluent-bit.conf already includes network-details.conf — Phase 7 activation must be explicit"
else
    _pass "CFG-20: fluent-bit.conf does not yet include network-details.conf (= scaffold-only as expected)"
fi

# CFG-13/14: GA DNS entries in ga-services.conf (single source of truth for endpoint IPs)
grep -q 'influx.greenautarky.com' "${TARGET}/etc/ga-services.conf" 2>/dev/null \
  && _pass "CFG-13: ga-services.conf has influx host" \
  || _fail "CFG-13: ga-services.conf missing influx host"

grep -q 'loki.greenautarky.com' "${TARGET}/etc/ga-services.conf" 2>/dev/null \
  && _pass "CFG-14: ga-services.conf has loki host" \
  || _fail "CFG-14: ga-services.conf missing loki host"

# CFG-15/16: Service ordering
grep -q 'netbird' "${TARGET}/etc/systemd/system/telegraf.service" 2>/dev/null \
  && _pass "CFG-15: telegraf.service ordered after netbird" \
  || _fail "CFG-15: telegraf.service missing netbird ordering"

grep -q 'netbird' "$FB_SVC" 2>/dev/null \
  && _pass "CFG-16: fluent-bit.service ordered after netbird" \
  || _fail "CFG-16: fluent-bit.service missing netbird ordering"

# CFG-19/20: parsers.conf
[[ -f "${TARGET}/etc/fluent-bit/parsers.conf" ]] \
  && _pass "CFG-19: parsers.conf exists" \
  || _fail "CFG-19: parsers.conf missing"

grep -q 'homeassistant' "${TARGET}/etc/fluent-bit/parsers.conf" 2>/dev/null \
  && _pass "CFG-20: parsers.conf has homeassistant parser" \
  || _fail "CFG-20: parsers.conf missing homeassistant parser"

# CFG-22: storage buffer
grep -qE 'storage\.total_limit_size\s+300M' "${TARGET}/etc/fluent-bit/fluent-bit.conf" 2>/dev/null \
  && _pass "CFG-22: fluent-bit storage buffer >= 300M" \
  || _fail "CFG-22: fluent-bit storage buffer not 300M"

# CFG-23: ga-manage-ethernet script on rootfs
[[ -x "${TARGET}/usr/sbin/ga-manage-ethernet" ]] \
  && _pass "CFG-23: ga-manage-ethernet script exists and executable" \
  || _fail "CFG-23: ga-manage-ethernet NOT found on rootfs"

# CFG-24: ga-ethernet-guard.service exists and enabled
[[ -f "${TARGET}/etc/systemd/system/ga-ethernet-guard.service" ]] \
  && _pass "CFG-24a: ga-ethernet-guard.service unit exists" \
  || _fail "CFG-24a: ga-ethernet-guard.service NOT found"
[[ -L "${TARGET}/etc/systemd/system/multi-user.target.wants/ga-ethernet-guard.service" ]] \
  && _pass "CFG-24b: ga-ethernet-guard.service enabled at boot" \
  || _fail "CFG-24b: ga-ethernet-guard.service NOT enabled"

# CFG-49: ga-ethernet-force shipped ON by default (operator decision 2026-07-30)
# Provisioning runs over Ethernet, not a WLAN per bench, so the image carries the
# override. Asserted on the real artifact ($OUT/images/boot), not on the board
# hook's source — a hook that is present but never runs would pass a grep.
#
# The second half matters more than the first. Shipping the marker moves the
# safety from "presence proves physical access" (no longer true) to "the
# provisioner removes it before the unit leaves". So the exit gate is asserted
# too: without it, a unit could ship with an interface up that its owner never
# agreed to, and nothing in the build would notice.
_ETHF_BOOT="${OUT}/images/boot/ga-ethernet-force"
if [[ -d "${OUT}/images/boot" ]]; then
  [[ -f "$_ETHF_BOOT" ]] \
    && _pass "CFG-49a: /mnt/boot/ga-ethernet-force present in boot artifact (provisioning default)" \
    || _fail "CFG-49a: ethernet-force marker MISSING from boot artifact — provisioning would have no uplink"
else
  # Fall back to the hook source so a target-only run still says something.
  if grep -q 'BOOT_DATA}/ga-ethernet-force' \
       "${_RBT_ROOT}/$(ga_board_var BOARD_BASE "$_RBT_BOARD" 2>/dev/null || echo __no_such_board__)/haos-hook.sh" 2>/dev/null; then
    _pass "CFG-49a: board hook writes the ethernet-force marker (source check — no boot artifact in this run)"
  else
    _fail "CFG-49a: board hook does not write the ethernet-force marker"
  fi
fi

# BLD-VCC-01 (Odoo #1900): the boot artifact carries the vccio5 = 3.3 V DTB
# variants next to the legacy 1.8 V DTBs, and they differ in that one property.
# The bank is physically 3.3 V (#1484, measured 2026-11-11); fresh flashes boot
# the variant via ga_vccio5=3v3 in haos-config.txt. A missing variant would make
# boot.scr fall back to 1.8 V on exactly the devices meant to leave it. Checked
# on the real artifact with the host fdtget the hook used. The expected
# regulators are pinned by NAME (vcc_1v8 / vcc_3v3), resolved via __symbols__.
if [[ "$_RBT_BOARD" == ihost ]]; then
  if [[ -d "${OUT}/images/boot" ]]; then
    _vfg="${OUT}/host/bin/fdtget"
    for _soc in rv1126 rv1109; do
      _vb="${OUT}/images/boot/${_soc}-sonoff-ihost.dtb"
      _vv="${OUT}/images/boot/${_soc}-sonoff-ihost-vccio5-3v3.dtb"
      if [[ ! -f "$_vv" ]]; then
        _fail "BLD-VCC-01: ${_soc}-sonoff-ihost-vccio5-3v3.dtb MISSING from the boot artifact — ga_vccio5=3v3 devices would fall back to 1.8 V"
        continue
      fi
      if [[ ! -x "$_vfg" ]]; then
        _fail "BLD-VCC-01: ${_vfg} not found — cannot verify the ${_soc} variant (host-dtc must be in the defconfig)"
        continue
      fi
      _viod="$("$_vfg" "$_vb" /__symbols__ pmu_io_domains 2>/dev/null)"
      _vp18="$("$_vfg" -t x "$_vb" "$("$_vfg" "$_vb" /__symbols__ vcc_1v8 2>/dev/null)" phandle 2>/dev/null)"
      _vp33="$("$_vfg" -t x "$_vb" "$("$_vfg" "$_vb" /__symbols__ vcc_3v3 2>/dev/null)" phandle 2>/dev/null)"
      _vbase="$("$_vfg" -t x "$_vb" "$_viod" vccio5-supply 2>/dev/null)"
      _vvar="$("$_vfg" -t x "$_vv" "$_viod" vccio5-supply 2>/dev/null)"
      if [[ -n "$_vp18" && -n "$_vp33" && "$_vbase" == "$_vp18" && "$_vvar" == "$_vp33" ]]; then
        _pass "BLD-VCC-01: ${_soc}: base DTB vccio5 -> vcc_1v8, vccio5-3v3 DTB -> vcc_3v3"
      else
        _fail "BLD-VCC-01: ${_soc}: base vccio5-supply='${_vbase}' (want vcc_1v8 '${_vp18}'), variant='${_vvar}' (want vcc_3v3 '${_vp33}')"
      fi
    done
  else
    _skip "BLD-VCC-01: vccio5 3.3 V DTB variants in the boot artifact" "no ${OUT}/images/boot in this run"
  fi
fi

# BLD-ETH-01: the OTA bundle must NOT carry the ethernet-force marker.
#
# The SD image carries it on purpose (CFG-49a); the bundle must not, because
# RAUC's install_boot copies the bundle's boot partition over /mnt/boot
# wholesale and keeps only *.txt and grubenv. A marker inside the bundle is
# therefore RE-CREATED on every device an update reaches — customer units where
# the LAN socket was never on included. Measured on the rc43 bundle 2026-09-19,
# where it was exactly that:
#   unsquashfs …raucb -> boot.vfat -> `GA-ETH~1  112  ga-ethernet-force`
# It had been harmless only while ga-ethernet-retire.path beat
# ga-ethernet-guard.service to the file; #582 fixed that race and made the
# restored marker effective, fleet-wide, with nobody deciding it.
#
# TWO FIXTURES, ONE RUN, and neither is padding:
#   must-NOT-flag  the bundle's boot.vfat  -> the regression this guards
#   must-flag      the SD image's boot.vfat -> proof the detector still works
# A detector that silently stopped matching would pass the first half forever.
# So if the SD half does not match, this FAILS and says the detector is broken
# — it never reports the bundle clean on the strength of a check that cannot
# find anything anywhere.
#
# Discriminator: the FAT 8.3 alias `GA-ETH~1`. The long name is stored UTF-16LE
# and a plain grep misses it — measured on the live artifact, where the UTF-16
# probe scored 0 and the alias scored 1.
_ETH_NEEDLE='GA-ETH'
_eth_sd_vfat="${OUT}/images/boot.vfat"
_eth_bundle="$(ls -t "${OUT}"/images/*.raucb 2>/dev/null | head -1)"
_eth_rootfs="${OUT}/images/rootfs.erofs"
_eth_unsq="$(find "${OUT}/host" -name unsquashfs -type f -perm -u+x 2>/dev/null | head -1)"
[[ -n "$_eth_unsq" ]] || _eth_unsq="$(command -v unsquashfs 2>/dev/null || true)"

if [[ -n "$_eth_bundle" && -f "$_eth_rootfs" && ! "$_eth_bundle" -nt "$_eth_rootfs" ]]; then
  _fail "BLD-ETH-01: the newest bundle ($(basename "$_eth_bundle")) is OLDER than rootfs.erofs — left over from an earlier build. This run produced no bundle to inspect."
elif [[ -z "$_eth_bundle" || -z "$_eth_unsq" || ! -f "$_eth_sd_vfat" ]]; then
  # A build output with a rootfs is a release candidate (one build mode,
  # ADR-0027 D9): there a skip is not acceptable. A source-tree-only run (CI,
  # no rootfs) legitimately has nothing to inspect.
  if [[ -f "$_eth_rootfs" ]]; then
    _fail "BLD-ETH-01: could not run on a build output (bundle='${_eth_bundle:-none}' unsquashfs='${_eth_unsq:-none}' sd_vfat='${_eth_sd_vfat}') — an image may not ship without this evidence."
  else
    _skip "BLD-ETH-01: OTA bundle carries no ethernet-force marker" "no bundle, no unsquashfs, or no SD boot.vfat in this run"
  fi
else
  _eth_tmp="$(mktemp -d)"
  if "$_eth_unsq" -q -n -d "${_eth_tmp}/x" "$_eth_bundle" boot.vfat >/dev/null 2>&1 \
     && [[ -f "${_eth_tmp}/x/boot.vfat" ]]; then
    # must-flag half first: if the detector cannot find the marker where it is
    # KNOWN to be, nothing it says about the bundle is evidence.
    if grep -aq "$_ETH_NEEDLE" "$_eth_sd_vfat" 2>/dev/null; then
      if grep -aq "$_ETH_NEEDLE" "${_eth_tmp}/x/boot.vfat" 2>/dev/null; then
        _fail "BLD-ETH-01: the OTA bundle CARRIES /ga-ethernet-force — every device this update reaches gets its LAN socket forced up at the next boot, whether or not anyone asked. The bundle must be built from boot-ota.vfat."
      else
        _pass "BLD-ETH-01: OTA bundle has no ethernet-force marker, SD image still does (detector verified against the SD artifact in the same run)"
      fi
    else
      _fail "BLD-ETH-01: DETECTOR BROKEN — '$_ETH_NEEDLE' not found in the SD boot.vfat either, where the marker is known to be (CFG-49a). Refusing to call the bundle clean on the strength of a check that matches nothing."
    fi
  else
    _fail "BLD-ETH-01: could not extract boot.vfat from $(basename "$_eth_bundle") — the bundle's boot partition could not be inspected."
  fi
  rm -rf "$_eth_tmp"
fi

if [[ -x "$(dirname "${BASH_SOURCE[0]}")/ethernet_force/test.sh" ]]; then
  _pass "CFG-49b: the shipping gate exists (tests/ga_tests/ethernet_force)"
else
  _fail "CFG-49b: shipping gate MISSING — nothing would catch a unit shipping with the override still on"
fi

# CFG-49c/d: the thing that actually removes the marker.
# CFG-49b only proves a GATE exists. A gate with nothing behind it is what this
# device fleet had for six weeks: the removal was documented in three comments
# and implemented nowhere, so every unit shipped with eth0 forced up (Odoo #750,
# and the precondition for the #753 NetworkManager storm). Asserted on the
# rootfs artifact, and the enablement symlink separately from the unit file —
# a unit that ships disabled removes nothing.
[[ -f "${TARGET}/etc/systemd/system/ga-ethernet-retire.path"    && -f "${TARGET}/etc/systemd/system/ga-ethernet-retire.service" ]] \
  && _pass "CFG-49c: ga-ethernet-retire.path + .service on rootfs (automatic removal exists)" \
  || _fail "CFG-49c: retire units MISSING — the override would ship live on every unit"
[[ -L "${TARGET}/etc/systemd/system/paths.target.wants/ga-ethernet-retire.path" ]] \
  && _pass "CFG-49d: ga-ethernet-retire.path enabled at boot" \
  || _fail "CFG-49d: ga-ethernet-retire.path NOT enabled — the watcher never arms"
grep -q '^  retire)' "${TARGET}/usr/sbin/ga-manage-ethernet" 2>/dev/null \
  && _pass "CFG-49e: ga-manage-ethernet implements the retire action the unit calls" \
  || _fail "CFG-49e: ga-manage-ethernet has no 'retire' action — the unit would fail at ExecStart"

# CFG-49f/g: the watcher must be a ONE-SHOT, not a hot loop.
# A .path unit re-activates its unit the moment that unit goes inactive while
# the watched path still exists — and the watched path (.ga_converged) exists
# for the rest of the device's life. So a triggered unit that exits instantly
# is re-triggered instantly: measured at ~25 activations/second, pinning PID 1
# on a core and flooding the journal on every converged device. Two conditions
# have to hold for the pair to terminate, and each gets its own assertion
# because they fail independently.
! grep -q '^ConditionPathExists=' "${TARGET}/etc/systemd/system/ga-ethernet-retire.service" 2>/dev/null \
  && _pass "CFG-49f: retire.service carries no ConditionPathExists (a skipped unit re-triggers its .path forever)" \
  || _fail "CFG-49f: retire.service has ConditionPathExists — an unmet condition makes it exit instantly and the .path re-triggers it in a hot loop"
grep -qE '^ExecStartPost=.*systemctl.*stop[[:space:]]+ga-ethernet-retire\.path' "${TARGET}/etc/systemd/system/ga-ethernet-retire.service" 2>/dev/null \
  && _pass "CFG-49g: retire.service disarms its own .path after firing (bounded to one run)" \
  || _fail "CFG-49g: retire.service never stops ga-ethernet-retire.path — the watcher keeps re-firing after the marker is gone"
grep -q '^ConditionPathExists=/mnt/boot/ga-ethernet-force' "${TARGET}/etc/systemd/system/ga-ethernet-retire.path" 2>/dev/null \
  && _pass "CFG-49h: retire.path does not arm on a device with nothing to retire" \
  || _fail "CFG-49h: retire.path has no ConditionPathExists — it arms on every boot of every already-retired device"
# CFG-49i/j (ADR-0041): the trigger is ga_manager's marker in its OWN data dir
# under the pinned slug, and the unit re-checks it before retiring. The /share
# copy is mounted into every share:rw add-on and must not reach /mnt/boot.
grep -qx 'PathExists=/mnt/data/supervisor/addons/data/99f1cad4_ga_manager/.ga_converged' "${TARGET}/etc/systemd/system/ga-ethernet-retire.path" 2>/dev/null \
  && grep -qx 'PathExists=/mnt/data/supervisor/apps/data/99f1cad4_ga_manager/.ga_converged' "${TARGET}/etc/systemd/system/ga-ethernet-retire.path" 2>/dev/null \
  && _pass "CFG-49i: retire.path watches ga_manager's pinned data dir, not /share" \
  || _fail "CFG-49i: retire.path does not watch addons/data|apps/data/99f1cad4_ga_manager/.ga_converged (both, Supervisor 2025.11 and 2026.10+)"
# DR-B01 (Odoo #1610): the Supervisor data-root resolver is shipped, and the
# shipped files that depend on it ask it, in the shape the gate pins
# (scripts/check-data-root.py runs on the sources in CI; this is the image half).
_DR_LIB="${TARGET}/usr/libexec/ga-data-root.sh"
_dr_users="$(grep -l 'ga-data-root.sh' "${TARGET}"/usr/libexec/* "${TARGET}"/usr/sbin/* 2>/dev/null | wc -l)"
if [[ -s "$_DR_LIB" ]] && bash -n "$_DR_LIB" 2>/dev/null && grep -q '^ga_data_root()' "$_DR_LIB" && [[ "$_dr_users" -ge 8 ]]; then
  _pass "DR-B01: /usr/libexec/ga-data-root.sh installed; ${_dr_users} shipped scripts source it"
else
  _fail "DR-B01: ga-data-root.sh missing/invalid or too few consumers (${_dr_users}, want >= 8, the DSGW board has no iHost overlay) — Supervisor 2026.10 data root unresolved"
fi
grep -qE '^ExecStart=/usr/sbin/ga-manage-ethernet retire-if-converged$' "${TARGET}/etc/systemd/system/ga-ethernet-retire.service" 2>/dev/null \
  && grep -q '^  retire-if-converged)' "${TARGET}/usr/sbin/ga-manage-ethernet" 2>/dev/null \
  && _pass "CFG-49j: retire.service runs retire-if-converged, and the script implements it" \
  || _fail "CFG-49j: retire.service does not run a retire-if-converged the script implements"

# CFG-28/29: removed — ga-dns-inject replaced by Supervisor fork DNS handling

# CFG-30: OpenStick auto-connect
[[ -x "${TARGET}/usr/sbin/ga-openstick-autoconnect" ]] \
  && _pass "CFG-30a: ga-openstick-autoconnect script exists and executable" \
  || _fail "CFG-30a: ga-openstick-autoconnect NOT found"

[[ -f "${TARGET}/etc/systemd/system/ga-openstick-autoconnect.service" ]] \
  && _pass "CFG-30b: ga-openstick-autoconnect.service exists" \
  || _fail "CFG-30b: ga-openstick-autoconnect.service NOT found"

[[ -f "${TARGET}/etc/systemd/system/ga-openstick-autoconnect.timer" ]] \
  && _pass "CFG-30c: ga-openstick-autoconnect.timer exists" \
  || _fail "CFG-30c: ga-openstick-autoconnect.timer NOT found"

[[ -L "${TARGET}/etc/systemd/system/timers.target.wants/ga-openstick-autoconnect.timer" ]] \
  && _pass "CFG-30d: ga-openstick-autoconnect.timer enabled" \
  || _fail "CFG-30d: ga-openstick-autoconnect.timer NOT enabled"

echo ""
echo "--- Telemetry consent gate ---"

# TEL-BLD-01: ga-telemetry-gate script exists
[[ -x "${TARGET}/usr/sbin/ga-telemetry-gate" ]] \
  && _pass "TEL-BLD-01: ga-telemetry-gate script exists and executable" \
  || _fail "TEL-BLD-01: ga-telemetry-gate NOT found on rootfs"

# TEL-BLD-02: ga-telemetry-gate supports write mode
grep -q 'write_markers' "${TARGET}/usr/sbin/ga-telemetry-gate" 2>/dev/null \
  && _pass "TEL-BLD-02: ga-telemetry-gate has write_markers function" \
  || _fail "TEL-BLD-02: ga-telemetry-gate missing write_markers"

# TEL-BLD-03: telegraf.service has ConditionPathExists for consent
grep -q 'ConditionPathExists=.*ga-consent-metrics' "${TARGET}/etc/systemd/system/telegraf.service" 2>/dev/null \
  && _pass "TEL-BLD-03: telegraf.service gated by consent marker" \
  || _fail "TEL-BLD-03: telegraf.service NOT gated — will run without consent!"

# TEL-BLD-04: fluent-bit.service has ConditionPathExists for consent
FB_SVC_TEL="${TARGET}/usr/lib/systemd/system/fluent-bit.service"
grep -q 'ConditionPathExists=.*ga-consent-error_logs' "$FB_SVC_TEL" 2>/dev/null \
  && _pass "TEL-BLD-04: fluent-bit.service gated by consent marker" \
  || _fail "TEL-BLD-04: fluent-bit.service NOT gated — will run without consent!"

# TEL-BLD-05: ga-telemetry-consent.service exists
[[ -f "${TARGET}/etc/systemd/system/ga-telemetry-consent.service" ]] \
  && _pass "TEL-BLD-05: ga-telemetry-consent.service exists" \
  || _fail "TEL-BLD-05: ga-telemetry-consent.service NOT found"

# TEL-BLD-06: no unit in the image names hassio-supervisor.service. The image
# ships haos-supervisor.service (HAOS 18.x name; hassos-supervisor.service stays
# as an alias for fielded ga-bootstrap units); an After=/Before=/Wants= on the other name is
# a silent no-op (this check used to ASSERT the consent unit's After= on it, so
# it was green on an ordering that never existed). The source tree is linted by
# scripts/check-unit-refs.py; this is the same question asked of the built
# rootfs, which also holds units installed by packages.
_hsup=$(grep -rlE '^[^#]*hassio-supervisor\.service' "${TARGET}/etc/systemd" "${TARGET}/usr/lib/systemd" 2>/dev/null | head -5)
[[ -f "${TARGET}/usr/lib/systemd/system/haos-supervisor.service" && -z "$_hsup" ]] \
  && _pass "TEL-BLD-06: haos-supervisor.service shipped, no unit names hassio-supervisor.service" \
  || _fail "TEL-BLD-06: haos-supervisor.service missing or units name hassio-supervisor.service: ${_hsup:-<none>}"

# UNITREF-01/02: the unit-reference lint, over the tree AS SYNCED. CI lints the
# source tree, where the components scripts/sync-components.sh pulls in at build
# time (ga-bootstrap's units, ...) do not exist, so a name those units order
# against that no longer resolves is invisible there. 18.x renamed
# hassos-supervisor.service to haos-supervisor.service; ga-bootstrap.service
# (synced) still Requires= the old name and, without the alias, would have lost
# its start job on every fresh device (SUP-11 class) with a green CI. This runs
# the same lint after the sync, in the build tree, so the synced units are read.
_UR_LINT="${_RBT_ROOT}/scripts/check-unit-refs.py"
_UR_SYNCED="${_RBT_ROOT}/${GA_LAYER_DIR}/rootfs-overlay/etc/systemd/system/ga-bootstrap.service"
if [[ ! -f "$_UR_SYNCED" ]]; then
  _missing_in_image "UNITREF-02" "the synced ga-bootstrap.service is not in ${GA_LAYER_DIR}/rootfs-overlay -- the lint would not see any synced unit (sync-components.sh not run?)"
elif [[ ! -x "$_UR_LINT" ]]; then
  _fail "UNITREF-01: ${_UR_LINT} missing or not executable -- the synced units are unlinted"
else
  _pass "UNITREF-02: the synced ga-bootstrap.service is in the linted tree"
  _ur_out="$("$_UR_LINT" 2>&1)"; _ur_rc=$?
  # Pinned, expiring exemptions for findings in synced components (sibling
  # repos). Each removes only the finding lines that name its path AND key; an
  # expired one, or one that matches nothing any more, is itself a failure.
  _ur_ex="${_RBT_ROOT}/tests/ga_tests/unit_refs_synced.exempt"
  _ur_left="$_ur_out" _ur_exn=0 _ur_bad=""
  if [[ -f "$_ur_ex" ]]; then
    while IFS='|' read -r _ex_path _ex_key _ex_exp _ex_why; do
      [[ -z "$_ex_path" || "$_ex_path" == \#* ]] && continue
      _ex_hits="$(grep -F -- "$_ex_path" <<<"$_ur_left" | grep -cF -- " ${_ex_key}" || true)"
      if [[ "$_ex_exp" < "$(date +%F)" ]]; then _ur_bad+="[expired ${_ex_exp}: ${_ex_path} ${_ex_key}] "; fi
      if [[ "${_ex_hits:-0}" -eq 0 ]]; then _ur_bad+="[stale, matches nothing: ${_ex_path} ${_ex_key} - delete it] "; continue; fi
      _ur_left="$(grep -vF -- "$_ex_path" <<<"$_ur_left"; grep -F -- "$_ex_path" <<<"$_ur_left" | grep -vF -- " ${_ex_key}" || true)"
      _ur_exn=$((_ur_exn + _ex_hits))
    done < "$_ur_ex"
  fi
  # What is left, minus the lint's own summary line, is a finding.
  _ur_findings="$(grep -vE '^check-unit-refs: ' <<<"$_ur_left" | grep -v '^$' || true)"
  if [[ "$_ur_rc" -gt 1 ]]; then
    _fail "UNITREF-01: unit-reference lint could not judge (rc=${_ur_rc}): $(head -n 3 <<<"$_ur_out" | tr '\n' ' ')"
  elif [[ -n "$_ur_findings" || -n "$_ur_bad" ]]; then
    _fail "UNITREF-01: unit-reference lint over the synced tree: ${_ur_bad}$(head -n 5 <<<"$_ur_findings" | tr '\n' ' ')"
  else
    _pass "UNITREF-01: every unit name the shipped units (synced overlays included) refer to resolves ($(grep -E '^check-unit-refs: ' <<<"$_ur_out" | head -n1 | sed 's/^check-unit-refs: //'); ${_ur_exn} finding(s) under a pinned exemption)"
  fi
fi

# TEL-BLD-07: ga-telemetry-gate checks GA_TELEMETRY_FORCE override
grep -q 'GA_TELEMETRY_FORCE' "${TARGET}/usr/sbin/ga-telemetry-gate" 2>/dev/null \
  && _pass "TEL-BLD-07: ga-telemetry-gate supports FORCE override" \
  || _fail "TEL-BLD-07: ga-telemetry-gate missing FORCE override — dev devices won't work"

# TEL-BLD-08: ga-telemetry-consent.service enabled
[[ -L "${TARGET}/etc/systemd/system/multi-user.target.wants/ga-telemetry-consent.service" ]] \
  && _pass "TEL-BLD-08: ga-telemetry-consent.service enabled" \
  || _fail "TEL-BLD-08: ga-telemetry-consent.service NOT enabled"

echo ""
echo "--- GA services config (centralized endpoint IPs) ---"

# SVC-01: ga-services.conf exists on rootfs
[[ -f "${TARGET}/etc/ga-services.conf" ]] \
  && _pass "SVC-01: ga-services.conf exists on rootfs" \
  || _fail "SVC-01: ga-services.conf NOT found"

# SVC-02: ga-services.conf has GA_SERVICES_IP
grep -q 'GA_SERVICES_IP=' "${TARGET}/etc/ga-services.conf" 2>/dev/null \
  && _pass "SVC-02: ga-services.conf has GA_SERVICES_IP" \
  || _fail "SVC-02: ga-services.conf missing GA_SERVICES_IP"

# SVC-03: ga-services.conf has all three service hostnames
grep -q 'GA_INFLUX_HOST=' "${TARGET}/etc/ga-services.conf" 2>/dev/null \
  && grep -q 'GA_LOKI_HOST=' "${TARGET}/etc/ga-services.conf" 2>/dev/null \
  && grep -q 'GA_OTA_HOST=' "${TARGET}/etc/ga-services.conf" 2>/dev/null \
  && _pass "SVC-03: ga-services.conf has all service hostnames" \
  || _fail "SVC-03: ga-services.conf missing service hostnames"

# SVC-04: ga-update-hosts script exists and executable
[[ -x "${TARGET}/usr/sbin/ga-update-hosts" ]] \
  && _pass "SVC-04: ga-update-hosts script exists and executable" \
  || _fail "SVC-04: ga-update-hosts NOT found"

# SVC-04b: ga-update-hosts bounces ALL endpoint-bound telemetry shippers on an
# IP change. The set must match ga_manager identity-write's _SHIPPER_UNITS — a
# long-lived client left off this list keeps a cached connection to the stale
# backend IP after a cutover. fluent-bit.service (tier-1) was the one omitted.
# Fail closed if the assignment cannot be read (an empty match must never pass).
_ubh_endpoint_bound="$(sed -n 's/^ENDPOINT_BOUND_SERVICES=//p' "${TARGET}/usr/sbin/ga-update-hosts" 2>/dev/null | tr -d '"'\''')"
_svc04b_ok=1
for _svc in fluent-bit-tier0.service fluent-bit.service telegraf.service; do
  case " ${_ubh_endpoint_bound} " in
    *" ${_svc} "*) : ;;
    *) _svc04b_ok=0 ;;
  esac
done
[[ -n "${_ubh_endpoint_bound}" && "${_svc04b_ok}" -eq 1 ]] \
  && _pass "SVC-04b: ga-update-hosts ENDPOINT_BOUND_SERVICES covers all three telemetry shippers" \
  || _fail "SVC-04b: ga-update-hosts ENDPOINT_BOUND_SERVICES must list fluent-bit-tier0.service fluent-bit.service telegraf.service (got: '${_ubh_endpoint_bound:-<none>}')"

# SVC-05: ga-update-hosts.service exists
[[ -f "${TARGET}/etc/systemd/system/ga-update-hosts.service" ]] \
  && _pass "SVC-05: ga-update-hosts.service exists" \
  || _fail "SVC-05: ga-update-hosts.service NOT found"

# SVC-06: ga-update-hosts.service enabled
[[ -L "${TARGET}/etc/systemd/system/multi-user.target.wants/ga-update-hosts.service" ]] \
  && _pass "SVC-06: ga-update-hosts.service enabled" \
  || _fail "SVC-06: ga-update-hosts.service NOT enabled"

# SVC-06b: the Supervisor's name resolution is verified once its container runs
# (ga-update-hosts --verify-supervisor); without the unit a broken mount would
# only show up when the Supervisor cannot reach the OTA store.
[[ -L "${TARGET}/etc/systemd/system/multi-user.target.wants/ga-supervisor-hosts-check.service" ]] \
  && grep -q -- '--verify-supervisor' "${TARGET}/etc/systemd/system/ga-supervisor-hosts-check.service" 2>/dev/null \
  && _pass "SVC-06b: ga-supervisor-hosts-check.service enabled, runs --verify-supervisor" \
  || _fail "SVC-06b: ga-supervisor-hosts-check.service NOT enabled or not running --verify-supervisor"

# SVC-07: ga-update-hosts runs before supervisor
grep -qE '^Before=.*haos-supervisor\.service' "${TARGET}/etc/systemd/system/ga-update-hosts.service" 2>/dev/null \
  && _pass "SVC-07: ga-update-hosts ordered before supervisor" \
  || _fail "SVC-07: ga-update-hosts NOT ordered before supervisor"

# SVC-08: ga-defaults/hosts does NOT contain hardcoded IP
if grep -qE '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+.*greenautarky' "${TARGET}/usr/share/ga-defaults/hosts" 2>/dev/null; then
  _fail "SVC-08: ga-defaults/hosts still has hardcoded GA IP — should use ga-services.conf"
else
  _pass "SVC-08: ga-defaults/hosts has no hardcoded GA IPs (managed by ga-update-hosts)"
fi

echo ""
echo "--- NetworkManager WiFi defaults ---"

# NetworkManager reads NetworkManager.conf and then conf.d/*.conf in name order.
# Since HAOS 18.x the main file is upstream's (unmodified) and GA's settings are
# the drop-in conf.d/50-ga.conf, so every check below reads the EFFECTIVE
# configuration: the main file plus the drop-ins, comment lines removed (a
# value that only appears in a comment must not satisfy a check).
NM_DIR="${TARGET}/etc/NetworkManager"
NM_MAIN="${NM_DIR}/NetworkManager.conf"
NM_CONF="$(mktemp)"
if [[ -f "$NM_MAIN" ]]; then
  # shellcheck disable=SC2046  # conf.d names have no spaces; glob order = NM's order
  cat "$NM_MAIN" $(ls "${NM_DIR}"/conf.d/*.conf 2>/dev/null) | grep -vE '^[[:space:]]*[#;]' > "$NM_CONF"
else
  rm -f "$NM_CONF"
fi
if [[ -s "$NM_CONF" ]]; then
  # WIFI-01: MAC randomization disabled for scanning
  grep -q 'wifi.scan-rand-mac-address=no' "$NM_CONF" 2>/dev/null \
    && _pass "WIFI-01: scan MAC randomization disabled" \
    || _fail "WIFI-01: scan MAC randomization NOT disabled"

  # WIFI-02: Power save disabled
  grep -q 'wifi.powersave=2' "$NM_CONF" 2>/dev/null \
    && _pass "WIFI-02: WiFi power save disabled" \
    || _fail "WIFI-02: WiFi power save NOT disabled"

  # WIFI-03: Permanent MAC address
  grep -q 'wifi.cloned-mac-address=permanent' "$NM_CONF" 2>/dev/null \
    && _pass "WIFI-03: cloned-mac-address set to permanent" \
    || _fail "WIFI-03: cloned-mac-address NOT set to permanent"

  # WIFI-04: autoconnect retries are BOUNDED. This used to assert
  # connection.autoconnect-retries=0 (retry forever); that wedged the Supervisor
  # at 100 % CPU on a link-less eth0 (Odoo #753), so the global default is now 4
  # and NO [connection] override may cancel it. (The old grep stayed green on
  # master only because the explanatory comment contains the old string; the
  # effective config has the comments stripped.)
  _nm_retries="$(grep -E '^[[:space:]]*autoconnect-retries-default[[:space:]]*=' "$NM_CONF" | tail -n 1 | cut -d= -f2 | tr -d '[:space:]')"
  if [[ "$_nm_retries" =~ ^[1-9][0-9]*$ ]] \
     && ! grep -qE '^[[:space:]]*connection\.autoconnect-retries[[:space:]]*=[[:space:]]*0' "$NM_CONF"; then
    _pass "WIFI-04: autoconnect retries bounded (autoconnect-retries-default=${_nm_retries}, no connection.autoconnect-retries=0 override)"
  else
    _fail "WIFI-04: autoconnect retries NOT bounded (autoconnect-retries-default='${_nm_retries}', or a connection.autoconnect-retries=0 override cancels it)"
  fi

  # WIFI-05/06: NetworkManager 1.50 has NO global default for wifi.hidden or
  # connection.autoconnect-priority; in [connection-wifi-defaults] they only
  # produce "unknown key" warnings and never took effect. Assert they are NOT set
  # as active (uncommented) lines; priorities live in the profiles (WIFI-08b).
  grep -Eq '^[[:space:]]*(wifi\.hidden|connection\.autoconnect-priority)[[:space:]]*=' "$NM_CONF" 2>/dev/null \
    && _fail "WIFI-05: NM_CONF sets wifi.hidden / connection.autoconnect-priority (unknown to NM 1.50 as defaults)" \
    || _pass "WIFI-05: no unknown-to-NM keys (wifi.hidden, connection.autoconnect-priority) in the defaults section"
  # WIFI-06: install profile pins powersave off itself (first association)
  grep -q '^powersave=2$' "${TARGET}/usr/share/ga-wifi/GreenAutarky-Install.nmconnection" 2>/dev/null \
    && _pass "WIFI-06: Install WiFi profile ships powersave=2" \
    || _fail "WIFI-06: Install WiFi profile does not ship powersave=2"

  # WIFI-07: match-device targets wifi type
  grep -q 'match-device=type:wifi' "$NM_CONF" 2>/dev/null \
    && _pass "WIFI-07: WiFi defaults scoped to type:wifi" \
    || _fail "WIFI-07: WiFi defaults NOT scoped to type:wifi"
else
  _missing_in_image "WIFI-01..07" "${NM_MAIN} missing or empty -- the image has no NetworkManager configuration"
fi

# WIFI-09: iw ships (ga-wlan0-powersave-assert and ga-wifi-watchdog call it)
if [[ -x "${TARGET}/usr/sbin/iw" ]]; then
  _pass "WIFI-09: /usr/sbin/iw present"
else
  _missing_in_image "WIFI-09" "/usr/sbin/iw missing -- BR2_PACKAGE_IW not built in; powersave live-disable and wifi-watchdog rssi are dead"
fi

# WIFI-08: GreenAutarky-Install fallback WiFi connection
# NOTE: WiFi config lives in /usr/share/ga-wifi/ (not /etc/NetworkManager/system-connections/)
# because HAOS bind-mounts an overlay partition over /etc/NM/system-connections/.
# A first-boot service (ga-wifi-install.service) copies it to the overlay.
INSTALL_WIFI="${TARGET}/usr/share/ga-wifi/GreenAutarky-Install.nmconnection"
if [[ -f "$INSTALL_WIFI" ]]; then
  grep -q 'ssid=GreenAutarky-Install' "$INSTALL_WIFI" 2>/dev/null \
    && _pass "WIFI-08a: Install WiFi SSID configured" \
    || _fail "WIFI-08a: Install WiFi SSID missing"
  grep -q 'autoconnect-priority=-10' "$INSTALL_WIFI" 2>/dev/null \
    && _pass "WIFI-08b: Install WiFi low priority (Ethernet wins)" \
    || _fail "WIFI-08b: Install WiFi priority not set to -10"
  # Verify PSK was injected (not placeholder)
  if grep -q '__WIFI_INSTALL_PSK__' "$INSTALL_WIFI" 2>/dev/null; then
    _fail "WIFI-08c: Install WiFi PSK is still placeholder (secrets/wifi-install.psk missing?)"
  else
    grep -q 'psk=' "$INSTALL_WIFI" 2>/dev/null \
      && _pass "WIFI-08c: Install WiFi PSK injected" \
      || _fail "WIFI-08c: Install WiFi PSK field missing"
  fi
  # Verify permissions (NM requires 0600)
  PERMS=$(stat -c '%a' "$INSTALL_WIFI" 2>/dev/null)
  [[ "$PERMS" == "600" ]] \
    && _pass "WIFI-08d: Install WiFi file permissions 0600" \
    || _fail "WIFI-08d: Install WiFi permissions $PERMS (need 0600)"
else
  _fail "WIFI-08: GreenAutarky-Install.nmconnection not found in /usr/share/ga-wifi/"
fi

# WIFI-09: ga-overlay-init handles WiFi copy (consolidated service)
grep -q 'ga-wifi' "${TARGET}/usr/sbin/ga-overlay-init" 2>/dev/null \
  && _pass "WIFI-09: ga-overlay-init copies WiFi config to overlay" \
  || _fail "WIFI-09: ga-overlay-init missing WiFi copy logic"

# WIFI-11: OpenStick WiFi shared secret injected
OSTICK_KEY="${TARGET}/usr/share/ga-wifi/openstick-wifi.key"
if [[ -f "$OSTICK_KEY" ]]; then
  OSTICK_PERMS=$(stat -c '%a' "$OSTICK_KEY" 2>/dev/null)
  [[ "$OSTICK_PERMS" == "600" ]] \
    && _pass "WIFI-11a: openstick-wifi.key permissions 0600" \
    || _fail "WIFI-11a: openstick-wifi.key permissions $OSTICK_PERMS (need 0600)"
  OSTICK_LEN=$(tr -d '\n' < "$OSTICK_KEY" | wc -c)
  [[ "$OSTICK_LEN" == "64" ]] \
    && _pass "WIFI-11b: openstick-wifi.key is 64 hex chars (256-bit)" \
    || _fail "WIFI-11b: openstick-wifi.key length $OSTICK_LEN (expected 64)"
  grep -qE '^[0-9a-f]{64}$' "$OSTICK_KEY" 2>/dev/null \
    && _pass "WIFI-11c: openstick-wifi.key is valid hex" \
    || _fail "WIFI-11c: openstick-wifi.key is not valid hex"
else
  _skip "WIFI-11a..c" "openstick-wifi.key not found (secrets/openstick-wifi.key missing?)"
fi

# WIFI-10: WiFi config must NOT be in /etc/NM/system-connections (overlay hides it!)
if [[ -f "${TARGET}/etc/NetworkManager/system-connections/GreenAutarky-Install.nmconnection" ]]; then
  _fail "WIFI-10: WiFi config in /etc/NM/system-connections/ — will be hidden by HAOS overlay mount! Move to /usr/share/ga-wifi/"
else
  _pass "WIFI-10: WiFi config correctly NOT in overlaid /etc/NM/system-connections/"
fi

# WIFI-12: ga-wifi-watchdog recovers BOTH rtw88 runtime failures — degraded-TX
# (mode B) AND beacon-loss association flapping (mode C, #597). A regression that
# drops the mode-C detector would let a device flap offline for hours while the
# watchdog reports healthy, which is exactly the K0 gap this test guards.
WD="${TARGET}/usr/sbin/ga-wifi-watchdog"
if [[ -f "$WD" ]]; then
  grep -q 'failed to get tx report' "$WD" 2>/dev/null \
    && _pass "WIFI-12a: watchdog detects degraded-TX (mode B)" \
    || _fail "WIFI-12a: watchdog lost the degraded-TX detector"
  grep -q 'CTRL-EVENT-BEACON-LOSS' "$WD" 2>/dev/null \
    && _pass "WIFI-12b: watchdog detects beacon-loss flapping (mode C)" \
    || _fail "WIFI-12b: watchdog lost the beacon-loss detector (#597 regression)"
  # mode C must keep the strong-RSSI gate — a weak link legitimately loses beacons
  grep -q 'degraded_beacon' "$WD" 2>/dev/null && grep -q 'MIN_RSSI_DBM' "$WD" 2>/dev/null \
    && _pass "WIFI-12c: beacon-loss gated on strong RSSI (no reboot on a weak link)" \
    || _fail "WIFI-12c: beacon-loss detector not RSSI-gated"
else
  _fail "WIFI-12: ga-wifi-watchdog not found in /usr/sbin/"
fi

# WIFI-13: rtw88 SDIO runtime-PM disabled at boot via a udev rule in the
# NON-overlaid /usr/lib path (/etc/udev/rules.d is shadowed like modprobe.d).
RTW_PM_RULE="${TARGET}/usr/lib/udev/rules.d/81-ga-rtw88-runtime-pm.rules"
if [[ -f "$RTW_PM_RULE" ]]; then
  grep -q 'ATTR{power/control}="on"' "$RTW_PM_RULE" 2>/dev/null     && _pass "WIFI-13a: rtw88 SDIO runtime PM pinned on (power/control=on)"     || _fail "WIFI-13a: rtw88 runtime-PM rule does not set power/control=on"
  grep -q 'DRIVER=="rtw_8723ds"' "$RTW_PM_RULE" 2>/dev/null     && _pass "WIFI-13b: runtime-PM rule scoped to rtw_8723ds driver"     || _fail "WIFI-13b: runtime-PM rule not scoped to the rtw driver"
else
  _fail "WIFI-13: rtw88 runtime-PM udev rule missing from /usr/lib/udev/rules.d/"
fi
# WIFI-13c: must NOT live in the overlay-shadowed /etc/udev/rules.d
[[ -f "${TARGET}/etc/udev/rules.d/81-ga-rtw88-runtime-pm.rules" ]]   && _fail "WIFI-13c: runtime-PM rule in /etc/udev/rules.d — shadowed by overlay! Use /usr/lib/udev/rules.d/"   || _pass "WIFI-13c: runtime-PM rule correctly NOT in overlaid /etc/udev/rules.d"

# WIFI-14: mode C is SAFE for a fleet-wide interference event — beacon-loss that
# a reload doesn't clear must REPORT, never reboot (only a TX-hang reboots).
WD="${TARGET}/usr/sbin/ga-wifi-watchdog"
if grep -q 'record_action "report-interference"' "$WD" 2>/dev/null \
   && grep -q 'reporting only, no radio action' "$WD" 2>/dev/null; then
  _pass "WIFI-14a: beacon-loss-only degraded reports, does not escalate to reboot"
else
  _fail "WIFI-14a: mode C could reboot on beacon-loss — reboot guarded only by degraded_tx is missing (fleet interference = reboot storm)"
fi
# guarded_reboot must be reachable ONLY under the degraded_tx branch
if awk '/if \[ "\$degraded_tx" -eq 1 \]; then/{f=1} f&&/guarded_reboot/{print "GR_UNDER_TX"; exit}' "$WD" | grep -q GR_UNDER_TX; then
  _pass "WIFI-14b: guarded_reboot gated behind degraded_tx"
else
  _fail "WIFI-14b: guarded_reboot not gated behind degraded_tx"
fi
# WIFI-14c: health surface written to the /share bridge for ga_manager /info
if grep -q 'SHARE_HEALTH="/mnt/data/supervisor/share/ga-wifi-health.json"' "$WD" 2>/dev/null    && grep -q '^write_health()' "$WD" 2>/dev/null; then
  _pass "WIFI-14c: WiFi-health surface written to /share for ga_manager /info"
else
  _fail "WIFI-14c: WiFi-health surface (/share/ga-wifi-health.json) missing"
fi

# WIFI-15: hard link actions go through ga-recover only (Odoo #2112); behaviour: tests/ga_tests/link_repair
for _f in ga-recover ga-watchdog-log; do
  [[ -x "${TARGET}/usr/libexec/$_f" ]] \
    && _pass "WIFI-15: $_f installed and executable" \
    || _fail "WIFI-15: /usr/libexec/$_f missing or not executable -- the watchdogs cannot repair or log"
done
for _f in ga-uplink-ladder ga-wifi-watchdog; do
  if grep -vE '^[[:space:]]*#' "${TARGET}/usr/sbin/$_f" 2>/dev/null | grep -qE 'rmmod|modprobe|systemctl reboot'; then
    _fail "WIFI-15: $_f reloads a driver or reboots by itself -- must go through ga-recover"
  else
    _pass "WIFI-15: $_f takes no hard action of its own"
  fi
done

# --- HAOS Overlay Safety Checks ---
# HAOS bind-mounts /mnt/overlay/etc/{hosts,hostname,systemd/timesyncd.conf,...}
# over the rootfs. Any file placed in these paths at build time will be INVISIBLE
# at runtime. GA defaults must live in /usr/share/ga-defaults/ and be copied to
# the overlay by ga-overlay-init.service on first boot.

# OVL-01: No GA content in overlaid /etc/hosts
if [[ -f "${TARGET}/etc/hosts" ]] && grep -q 'greenautarky' "${TARGET}/etc/hosts" 2>/dev/null; then
  _fail "OVL-01: /etc/hosts has GA entries — will be hidden by HAOS overlay! Use /usr/share/ga-defaults/hosts"
else
  _pass "OVL-01: /etc/hosts does not have GA entries (safe)"
fi

# OVL-02: GA DNS config in safe location (ga-services.conf, not overlaid /etc/hosts)
[[ -f "${TARGET}/etc/ga-services.conf" ]] && grep -q 'GA_SERVICES_IP' "${TARGET}/etc/ga-services.conf" 2>/dev/null \
  && _pass "OVL-02: GA DNS config in /etc/ga-services.conf (safe from overlay)" \
  || _fail "OVL-02: ga-services.conf missing or has no GA_SERVICES_IP"

# OVL-03: GA timesyncd.conf not in overlaid path (upstream's own default is OK).
# Upstream HAOS 18.x ships FallbackNTP=time.cloudflare.com in /etc/systemd/
# timesyncd.conf itself, so that string no longer identifies a GA file. A GA
# file in that path is recognised by (a) the GA layer shipping one in its
# rootfs-overlay, (b) the image's copy differing from upstream's, (c) GA naming.
_ovl03_up="${_RBT_ROOT}/${GA_HAOS_DIR:-}/buildroot-external/rootfs-overlay/etc/systemd/timesyncd.conf"
_ovl03_ga="${_RBT_ROOT}/${GA_LAYER_DIR}/rootfs-overlay/etc/systemd/timesyncd.conf"
_ovl03_img="${TARGET}/etc/systemd/timesyncd.conf"
if [[ -f "$_ovl03_ga" ]] \
   || grep -q 'greenautarky' "$_ovl03_img" 2>/dev/null \
   || { [[ -f "$_ovl03_up" && -f "$_ovl03_img" ]] && ! cmp -s "$_ovl03_up" "$_ovl03_img"; }; then
  _fail "OVL-03: GA timesyncd.conf in /etc/systemd/ — will be hidden by HAOS overlay! Use /usr/share/ga-defaults/"
else
  _pass "OVL-03: GA timesyncd.conf not in overlaid path (safe)"
fi

# OVL-04: timesyncd defaults in safe location
[[ -f "${TARGET}/usr/share/ga-defaults/timesyncd.conf" ]] \
  && _pass "OVL-04: timesyncd.conf in /usr/share/ga-defaults/" \
  || _fail "OVL-04: timesyncd.conf missing from /usr/share/ga-defaults/"

# OVL-05: ga-overlay-init service exists and enabled
[[ -f "${TARGET}/etc/systemd/system/ga-overlay-init.service" ]] \
  && _pass "OVL-05a: ga-overlay-init.service exists" \
  || _fail "OVL-05a: ga-overlay-init.service NOT found"
[[ -L "${TARGET}/etc/systemd/system/multi-user.target.wants/ga-overlay-init.service" ]] \
  && _pass "OVL-05b: ga-overlay-init.service enabled at boot" \
  || _fail "OVL-05b: ga-overlay-init.service NOT enabled"

# OVL-06: WiFi power save config NOT in overlaid /etc/ path
if [[ -f "${TARGET}/etc/NetworkManager/conf.d/99-disable-wifi-powersave.conf" ]]; then
  _fail "OVL-06: WiFi powersave config in /etc/ — will be hidden by overlay! Use /usr/share/ga-defaults/"
else
  _pass "OVL-06: WiFi powersave config correctly NOT in overlaid path"
fi

# OVL-06b: WiFi power save config in ga-defaults
[[ -f "${TARGET}/usr/share/ga-defaults/NetworkManager/conf.d/99-disable-wifi-powersave.conf" ]] \
  && _pass "OVL-06b: WiFi powersave config in /usr/share/ga-defaults/" \
  || _fail "OVL-06b: WiFi powersave config missing from /usr/share/ga-defaults/"

# --- Additional rootfs checks ---

# (The audio-setup.service mask assertion that lived here moved to AUD-05 in
# the "Audio capture disabled" section below. It was numbered CFG-25, which
# was ALREADY taken by the /share signal-file test above — two different
# checks shared one ID. Moving it into the AUD-* namespace resolves that.)

# CFG-26: NM connectivity check configured
grep -q 'checkonline.greenautarky.com' "$NM_CONF" 2>/dev/null \
  && _pass "CFG-26a: NM connectivity check URI configured" \
  || _fail "CFG-26a: NM connectivity check URI missing"
grep -q 'response=NetworkManager is online' "$NM_CONF" 2>/dev/null \
  && _pass "CFG-26b: NM connectivity check response string set" \
  || _fail "CFG-26b: NM connectivity check response string missing"

# CFG-27: Fluent-Bit systemd filter includes ga-disk-guard.service
grep -q 'ga-disk-guard.service' "${TARGET}/etc/fluent-bit/fluent-bit.conf" 2>/dev/null \
  && _pass "CFG-27: Fluent-Bit captures ga-disk-guard logs" \
  || _fail "CFG-27: Fluent-Bit missing ga-disk-guard.service in systemd filter"

echo ""
echo "--- Environment ---"

# ENV-01: ga-env.conf
[[ -f "${TARGET}/etc/ga-env.conf" ]] \
  && _pass "ENV-01: ga-env.conf exists" \
  || _fail "ENV-01: ga-env.conf missing"

# ENV-02: the baked GA_ENV runtime label. One build mode since ADR-0027 D9, so
# the baked value is always `prod` (a device may still override it at runtime
# in /mnt/data/ga-env.conf; D10 replaces the label with fleet_env).
GA_ENV_VAL="$(grep '^GA_ENV=' "${TARGET}/etc/ga-env.conf" 2>/dev/null | cut -d= -f2)"
case "$GA_ENV_VAL" in
  prod) _pass "ENV-02: GA_ENV=$GA_ENV_VAL" ;;
  *) _fail "ENV-02: baked GA_ENV is '$GA_ENV_VAL', expected 'prod' (one build mode, ADR-0027 D9)" ;;
esac

# ENV-03: release safety checks — every build since ADR-0027 D9
if [[ -f "${TARGET}/etc/ga-env.conf" ]]; then
  # VERSION_SUFFIX must be set (not empty) for prod builds
  OS_RELEASE="${TARGET}/etc/os-release"
  [[ -f "$OS_RELEASE" ]] || OS_RELEASE="${TARGET}/usr/lib/os-release"
  PROD_VER="$(grep 'VERSION_ID=' "$OS_RELEASE" 2>/dev/null | cut -d= -f2)"
  # Must have at least 3 segments (e.g. 16.3.1.1, not just 16.3)
  if echo "$PROD_VER" | grep -qE '^[0-9]+\.[0-9]+\.[0-9]+'; then
    _pass "ENV-03a: Prod version has release suffix ($PROD_VER)"
  else
    _fail "ENV-03a: Prod build has NO release suffix ($PROD_VER) — bump VERSION_SUFFIX before releasing"
  fi
  # PRETTY_NAME must contain GreenAutarky BOS
  if grep -q 'GreenAutarky BOS' "$OS_RELEASE" 2>/dev/null; then
    _pass "ENV-03b: Prod build has GreenAutarky BOS branding"
  else
    _fail "ENV-03b: Prod build missing GreenAutarky BOS branding"
  fi
  # Image filename must be bos_ (not haos_ or gaos_)
  if ls "${OUT}/images/"bos_*.img.xz >/dev/null 2>&1; then
    _pass "ENV-03c: Prod image has bos_ prefix"
  else
    _fail "ENV-03c: Prod image missing bos_ prefix"
  fi
fi

# ENV-08: os-release (may be at /etc/os-release or /usr/lib/os-release)
{ grep -q 'GA_BUILD_ID' "${TARGET}/etc/os-release" 2>/dev/null || \
  grep -q 'GA_BUILD_ID' "${TARGET}/usr/lib/os-release" 2>/dev/null; } \
  && _pass "ENV-08: os-release has GA_BUILD_ID" \
  || _fail "ENV-08: os-release missing GA_BUILD_ID"

echo ""
echo "--- Services ---"

# CRASH-01: crash detection services enabled
SVC_DIR="${TARGET}/etc/systemd/system"
for svc in ga-crash-marker.service ga-boot-check.service; do
  if [[ -f "${TARGET}/usr/lib/systemd/system/${svc}" ]] || \
     [[ -L "${SVC_DIR}/sysinit.target.wants/${svc}" ]]; then
    _pass "CRASH-01: $svc installed"
  else
    _fail "CRASH-01: $svc missing"
  fi
done

# Service enable checks
for svc in netbird.service telegraf.service fluent-bit.service; do
  found=false
  for wants_dir in "${SVC_DIR}/multi-user.target.wants" "${TARGET}/usr/lib/systemd/system-preset"; do
    if [[ -L "${wants_dir}/${svc}" ]] || [[ -f "${wants_dir}/${svc}" ]]; then
      found=true; break
    fi
  done
  $found && _pass "SVC: $svc enabled" || _fail "SVC: $svc NOT enabled"
done

# DG-01: disk guard installed
[[ -f "${TARGET}/usr/sbin/ga_disk_guard" ]] || [[ -f "${TARGET}/usr/bin/ga_disk_guard" ]] \
  && _pass "DG-01: disk guard script installed" \
  || _fail "DG-01: disk guard script missing"

# CFR: connectivity flight recorder (why-offline attribution)
CFR_SCRIPT="${TARGET}/usr/sbin/ga-connectivity-recorder"
CFR_SVC="${SVC_DIR}/ga-connectivity-recorder.service"
[[ -f "${CFR_SCRIPT}" && -x "${CFR_SCRIPT}" ]] \
  && _pass "CFR-01: connectivity-recorder script present + executable" \
  || _fail "CFR-01: connectivity-recorder script missing or not executable"
[[ -f "${CFR_SVC}" ]] \
  && _pass "CFR-02: connectivity-recorder.service present" \
  || _fail "CFR-02: connectivity-recorder.service missing"
[[ -L "${SVC_DIR}/multi-user.target.wants/ga-connectivity-recorder.service" ]] \
  && _pass "CFR-03: connectivity-recorder.service enabled" \
  || _fail "CFR-03: connectivity-recorder.service NOT enabled"
grep -q '/mnt/data/supervisor/share' "${CFR_SCRIPT}" 2>/dev/null \
  && _pass "CFR-04: recorder writes to /share bridge (addon-readable)" \
  || _fail "CFR-04: recorder does not target the /share bridge"
grep -q 'ga-boot-check.service' "${CFR_SVC}" 2>/dev/null \
  && _pass "CFR-05: recorder ordered after ga-boot-check (boot verdict ready)" \
  || _fail "CFR-05: recorder not ordered after ga-boot-check"

echo ""
echo "--- Binaries ---"

# NetBird
NB="${TARGET}/usr/bin/netbird"
[[ -x "$NB" ]] \
  && _pass "BIN: netbird binary exists" \
  || _fail "BIN: netbird binary missing"

# OS-Agent
[[ -x "${TARGET}/usr/bin/os-agent" ]] \
  && _pass "BIN: os-agent binary exists" \
  || _fail "BIN: os-agent binary missing"

# OpenSSL CLI (needed for HMAC-SHA256 PSK derivation on device)
[[ -x "${TARGET}/usr/bin/openssl" ]] \
  && _pass "BIN: openssl binary exists" \
  || _fail "BIN: openssl binary missing (enable BR2_PACKAGE_LIBOPENSSL_BIN=y)"

echo ""
echo "--- Build artifacts ---"

# SD-01/02: the artefacts this build produced.
#
# `ls | head -1` sorts ALPHABETICALLY, and the timestamp is inside the filename,
# so it returned the OLDEST artefact in the directory. ${OUT}/images ACCUMULATES
# — six images and six bundles were sitting there when this was found — so both
# checks passed while naming a file from four days earlier. They are existence
# checks, so nothing was mis-verified; but the PASS line named a specific
# artefact, and a reader concludes that artefact was the subject. A status claim
# that misstates what was checked is a defect on its own.
#
# `ls -t` (newest first), which line ~1712 of this same file already uses for
# the bundle it picks. Two halves of one file disagreeing about how to find the
# current artefact is the same shape as the two halves of scan-cves.sh.
#
# The count is printed too: "which one" must never again be a guess.
_img_all=("${OUT}"/images/*.img.xz)
IMG_XZ="$(ls -t "${OUT}/images/"*.img.xz 2>/dev/null | head -1)"
if [[ -n "$IMG_XZ" ]]; then
  _pass "SD-01: Image file exists: $(basename "$IMG_XZ")$([[ ${#_img_all[@]} -gt 1 ]] && echo " (newest of ${#_img_all[@]} in ${OUT}/images)")"
else
  _fail "SD-01: No .img.xz found"
fi

# IMG-01: both RAUC slot pairs of the PRODUCED image carry identical, non-blank
# content. SRC-23 asserts the layout DECLARES an image for hassos-kernel1 and
# hassos-system1; this reads the bytes genimage actually wrote into the .img.xz
# SD-01 just found. A pre-#349 bake (2026-07-23) fails it with slot 1 all zeros,
# a post-#349 bake (2026-08-31) passes — both measured on real artefacts, 2-4 s
# each, streaming ~700 MB of the decompressed image and touching no disk.
# The gate's own red/green proof runs on every PR: tests/gates/slot_pairs.
# Resolved from this runner's own location: the gate ships in the same tree as
# this file, and SRC is only determined further down.
_slot_gate="$(cd "$(dirname "$0")/../.." && pwd)/scripts/check-slot-pairs.sh"
if [[ -z "$IMG_XZ" ]]; then
  _skip "IMG-01: both RAUC slot pairs identical in the produced image" "no .img.xz (SD-01 owns that failure)"
elif [[ ! -x "$_slot_gate" ]]; then
  _fail "IMG-01: gate missing or not executable: ${_slot_gate}"
else
  _slot_out="$("$_slot_gate" "$IMG_XZ" 2>&1)"; _slot_rc=$?
  if [[ "$_slot_rc" -eq 0 ]]; then
    _pass "IMG-01: both RAUC slot pairs carry identical, non-blank content in $(basename "$IMG_XZ")"
  elif [[ "$_slot_rc" -eq 1 ]]; then
    _fail "IMG-01: slot pairs DIFFER or are BLANK in $(basename "$IMG_XZ") — a fresh device would have no OS in its inactive slot"
    printf '%s\n' "$_slot_out" | sed 's/^/        /'
  else
    _fail "IMG-01: could not judge $(basename "$IMG_XZ") (gate rc=${_slot_rc}) — a verdict is required, not a skip"
    printf '%s\n' "$_slot_out" | sed 's/^/        /'
  fi
fi

# RAUC bundle
_raucb_all=("${OUT}"/images/*.raucb)
RAUCB="$(ls -t "${OUT}/images/"*.raucb 2>/dev/null | head -1)"
[[ -n "$RAUCB" ]] \
  && _pass "BLD: RAUC bundle exists" \
  || _fail "BLD: No .raucb found"

# RFLOOR-01/02: the GA release floor for OS updates.
# Every bundle must carry its GA release in the manifest ([meta.ga] release=),
# equal to the /etc/ga-release inside it, and the image must declare the RAUC
# pre-install handler that enforces it. A bundle without the release is
# refused by every device that runs the handler, so shipping one strands the
# fleet on its current release. Proven both ways by
# tests/gates/rauc_release_floor/selftest.sh.
_rf_rootfs="${OUT}/images/rootfs.erofs"
_rf_rel="$(head -n 1 "${TARGET}/etc/ga-release" 2>/dev/null | tr -d '\r\n')"
_rf_bundle="$(ls -t "${OUT}"/images/*.raucb 2>/dev/null | head -1)"
_rf_unsq="$(find "${OUT}/host" -name unsquashfs -type f -perm -u+x 2>/dev/null | head -1)"
[[ -n "$_rf_unsq" ]] || _rf_unsq="$(command -v unsquashfs 2>/dev/null || true)"
if [[ ! -f "$_rf_rootfs" ]]; then
  _skip "RFLOOR-01: bundle manifest carries the GA release" "no rootfs in this run (source tree only)"
elif [[ -z "$_rf_bundle" ]]; then
  _fail "RFLOOR-01: no bundle in ${OUT}/images although a rootfs was built — nothing to inspect is a failure, not a pass"
elif [[ ! "$_rf_bundle" -nt "$_rf_rootfs" ]]; then
  _fail "RFLOOR-01: the newest bundle ($(basename "$_rf_bundle")) is older than rootfs.erofs — left over from an earlier build"
elif [[ -z "$_rf_unsq" ]]; then
  _fail "RFLOOR-01: no unsquashfs (host or PATH) — the bundle manifest cannot be read"
else
  _rf_tmp="$(mktemp -d)"
  if "$_rf_unsq" -q -n -d "${_rf_tmp}/x" "$_rf_bundle" manifest.raucm >/dev/null 2>&1 \
     && [[ -f "${_rf_tmp}/x/manifest.raucm" ]]; then
    _rf_mf="${_rf_tmp}/x/manifest.raucm"
    # awk reads every [meta.ga] release= line; count them, never assume one.
    _rf_vals="$(awk '/^[[:space:]]*\[/{g=$0; gsub(/[[:space:]]/,"",g); next}
                    g=="[meta.ga]" && /^[[:space:]]*release[[:space:]]*=/{sub(/^[^=]*=[[:space:]]*/,""); sub(/[[:space:]]+$/,""); print}' "$_rf_mf")"
    _rf_n="$(printf '%s' "$_rf_vals" | grep -c . || true)"
    if ! grep -q '^\[update\]' "$_rf_mf"; then
      _fail "RFLOOR-01: DETECTOR BROKEN — extracted manifest.raucm has no [update] group; refusing to judge it"
    elif (( _rf_n == 0 )); then
      _fail "RFLOOR-01: bundle manifest has no [meta.ga] release= — every device running the release floor would refuse this bundle"
    elif (( _rf_n > 1 )); then
      _fail "RFLOOR-01: bundle manifest has ${_rf_n} [meta.ga] release= values — devices refuse an ambiguous release"
    elif [[ "$_rf_vals" != "$_rf_rel" ]]; then
      _fail "RFLOOR-01: bundle manifest release '${_rf_vals}' differs from the image's /etc/ga-release '${_rf_rel}'"
    else
      _pass "RFLOOR-01: bundle manifest carries [meta.ga] release=${_rf_vals} (= /etc/ga-release)"
    fi
  else
    _fail "RFLOOR-01: could not extract manifest.raucm from $(basename "$_rf_bundle")"
  fi
  rm -rf "$_rf_tmp"
fi

# BLD-VCC-02 (Odoo #1981, option B): the produced bundle carries the vccio5 install-check hook.
# The iHost image boots 3.3 V when a device has no ga_vccio5 key; field devices are kept on 1.8 V
# ONLY by the bundle hook that pins the running mode before any slot is written. A bundle without
# it would move every keyless field unit to 3.3 V at its next OTA. Read from the bundle itself
# (manifest [hooks] + the hook file it names), never assumed from the source (rule 61).
if [[ "$_RBT_BOARD" == ihost ]]; then
  if [[ ! -f "$_rf_rootfs" ]]; then
    _skip "BLD-VCC-02: bundle carries the vccio5 install-check hook" "no rootfs in this run (source tree only)"
  elif [[ -z "$_rf_bundle" || -z "$_rf_unsq" ]]; then
    _fail "BLD-VCC-02: no bundle or no unsquashfs although a rootfs was built — the hook cannot be verified"
  else
    _vh_tmp="$(mktemp -d)"
    if "$_rf_unsq" -q -n -d "${_vh_tmp}/x" "$_rf_bundle" >/dev/null 2>&1 && [[ -f "${_vh_tmp}/x/manifest.raucm" ]]; then
      _vh_mf="${_vh_tmp}/x/manifest.raucm"
      _vh_hooks="$(awk '/^[[:space:]]*\[/{g=$0; gsub(/[[:space:]]/,"",g); next}
                       g=="[hooks]" && /^[[:space:]]*hooks[[:space:]]*=/{sub(/^[^=]*=[[:space:]]*/,""); print}' "$_vh_mf")"
      _vh_file="$(awk '/^[[:space:]]*\[/{g=$0; gsub(/[[:space:]]/,"",g); next}
                      g=="[hooks]" && /^[[:space:]]*filename[[:space:]]*=/{sub(/^[^=]*=[[:space:]]*/,""); sub(/[[:space:]]+$/,""); print}' "$_vh_mf")"
      if [[ ";${_vh_hooks// /};" != *";install-check;"* ]]; then
        _fail "BLD-VCC-02: bundle manifest [hooks] does not declare install-check ('${_vh_hooks:-<none>}') — keyless field units would boot 3.3 V after the OTA"
      elif [[ -z "$_vh_file" || ! -f "${_vh_tmp}/x/${_vh_file}" ]]; then
        _fail "BLD-VCC-02: the hook file the manifest names ('${_vh_file:-<none>}') is not in the bundle"
      # the CALL, uncommented, inside the install-check branch — not just the text somewhere
      elif ! awk '/^[[:space:]]*install-check\)/{f=1} f&&/;;/{exit} f&&/^[[:space:]]*ga_vccio5_pin \|\| exit 11/{print "y"; exit}' "${_vh_tmp}/x/${_vh_file}" | grep -q y; then
        _fail "BLD-VCC-02: the bundle hook does not call ga_vccio5_pin in install-check (patches-haos/0113 missing?) — keyless field units would boot 3.3 V"
      else
        _pass "BLD-VCC-02: bundle declares install-check and its hook pins the running vccio5 mode (ga_vccio5_pin)"
      fi
    else
      _fail "BLD-VCC-02: could not extract the bundle"
    fi
    rm -rf "$_vh_tmp"
  fi
fi

_rf_conf="${TARGET}/etc/rauc/system.conf"
_rf_handler="/usr/lib/rauc/ga-release-floor"
if [[ ! -f "$_rf_conf" ]]; then
  if [[ -f "$_rf_rootfs" ]]; then
    _fail "RFLOOR-02: ${_rf_conf} missing from a built image"
  else
    _skip "RFLOOR-02: system.conf declares the release-floor handler" "no target tree in this run"
  fi
else
  _rf_decl="$(awk '/^[[:space:]]*\[/{g=$0; gsub(/[[:space:]]/,"",g); next}
                  g=="[handlers]" && /^[[:space:]]*pre-install[[:space:]]*=/{sub(/^[^=]*=[[:space:]]*/,""); sub(/[[:space:]]+$/,""); print}' "$_rf_conf")"
  if [[ "$_rf_decl" != "$_rf_handler" ]]; then
    _fail "RFLOOR-02: system.conf [handlers] pre-install is '${_rf_decl:-<unset>}', want ${_rf_handler} — the image would enforce no release floor"
  elif [[ ! -f "${TARGET}${_rf_handler}" ]]; then
    _fail "RFLOOR-02: ${_rf_handler} is declared but missing from the image — every install would fail"
  elif [[ ! -x "${TARGET}${_rf_handler}" ]]; then
    _fail "RFLOOR-02: ${_rf_handler} is not executable in the image — every install would fail"
  else
    _pass "RFLOOR-02: system.conf declares pre-install=${_rf_handler}, shipped executable"
  fi
fi

# version.json
VER_JSON="${OUT}/build/hassio-1.0.0/version.json"
if [[ -f "$VER_JSON" ]]; then
  # Supervisor and Core are both GA images; the other plugins mix registries.
  # A blanket "references greenautarky" grep is meaningless now; assert the
  # two image refs against their correct registries instead (see REG-01/02).
  SUP_IMG="$(jq -r '.images.supervisor // "unknown"' "$VER_JSON" 2>/dev/null)"
  CORE_IMG="$(jq -r '.images.core // "unknown"' "$VER_JSON" 2>/dev/null)"
  # Both images are GA-built now. Upstream stopped building Core for armv7 in
  # late 2025, so "stock upstream" no longer means "current" — it means frozen
  # at the last armv7 tag it ever produced and no longer maintained. The
  # armv7 bridge (greenautarky/ga-core-armv7) exists to keep this hardware on a
  # maintained Core, and this assertion is what makes the fleet actually use it.
  if [[ "$SUP_IMG" == *greenautarky* ]] && [[ "$CORE_IMG" == *greenautarky* ]]; then
    _pass "BLD: version.json registries correct (supervisor + core are GA-built)"
  else
    _fail "BLD: version.json registries wrong (supervisor='$SUP_IMG' core='$CORE_IMG')"
  fi

  CORE_TAG="$(jq -r '.core // "unknown"' "$VER_JSON" 2>/dev/null)"
  # A FLOOR, not an exact pin: any calver from 2026 on is acceptable, 2025 and
  # earlier is not. Checked numerically rather than by refusing ^2025\. so it
  # keeps working in 2027 without an edit — a guard that needs yearly
  # maintenance is a guard that will one day be edited to make a build pass.
  #
  # Why a floor at all: on 2026-09-09 the fleet was measured running 2025.11.3
  # while upstream stood at 2026.9.1, and nobody had noticed for ten months,
  # because nothing refused it. The bridge that could carry a current Core had
  # been proven on hardware three weeks earlier and never shipped.
  CORE_YEAR="${CORE_TAG%%.*}"
  if ! core_tag_ok "$CORE_TAG" "$(jq -r '.channel // ""' "$VER_JSON" 2>/dev/null)" "${GA_RELEASE:-}"; then
    _fail "BLD: Core tag is '$CORE_TAG' (expected HA calver like 2026.8.2 or 2026.8.2.1)"
  elif (( CORE_YEAR < 2026 )); then
    _fail "BLD-CORE-FLOOR: Core tag '$CORE_TAG' is from $CORE_YEAR — this fleet must not ship a Core older than 2026. A 2025 tag is the frozen stock armv7 image upstream stopped maintaining. Build one with greenautarky/ga-core-armv7 and pin that."
  else
    _pass "BLD: Core image tag is '$CORE_TAG' (>= 2026, GA-built)"
  fi

  # REG: Verify image refs use the correct registry — V1.2-clean retires the
  # Core fork: Supervisor stays a GA image, Core goes stock upstream.
  # Mirrors hassio.mk HASSIO_CONFIGURE_CMDS validation.
  [[ "$SUP_IMG" == *greenautarky* ]] \
    && _pass "REG-01: Supervisor image is greenautarky: $SUP_IMG" \
    || _fail "REG-01: Supervisor image is NOT greenautarky: $SUP_IMG"
  # REG-02: reversed 2026-09-09. V1.2-clean retired the Core fork and moved to
  # stock upstream, which was right while upstream still built armv7. It stopped
  # doing so in late 2025, so "stock" became "frozen". Core is a GA image again —
  # not the old fork, but the armv7 bridge, which tracks upstream releases.
  [[ "$CORE_IMG" == *greenautarky* ]] \
    && _pass "REG-02: Core image is the GA ${_RBT_ARCH} build: $CORE_IMG" \
    || _fail "REG-02: Core image is NOT a GA ${_RBT_ARCH} build: $CORE_IMG (upstream no longer builds armv7 — a stock image here is frozen)"

  # REG: No upstream or oliverc7 refs in version.json
  if grep -qE 'oliverc7|iHost-Open-Source' "$VER_JSON" 2>/dev/null; then
    _fail "REG-03: version.json has stale upstream refs (oliverc7 or iHost-Open-Source)"
  else
    _pass "REG-03: version.json has no stale upstream refs"
  fi

  # -----------------------------------------------------------------------
  # Version chain verification — catch "latest" or wrong-registry values
  # that break provisioning
  # -----------------------------------------------------------------------
  echo ""
  echo "--- Version chain verification ---"

  # VER-01: supervisor version is not "latest"
  VER_SUP="$(jq -r '.supervisor // "unknown"' "$VER_JSON" 2>/dev/null)"
  if [[ "$VER_SUP" == "latest" ]]; then
    _fail "VER-01: version.json supervisor is 'latest' (must be a real version)"
  elif [[ "$VER_SUP" =~ ^[0-9]+\.[0-9]+\.[0-9]+ ]]; then
    _pass "VER-01: version.json supervisor is a real version: $VER_SUP"
  else
    _fail "VER-01: version.json supervisor is unexpected value: '$VER_SUP'"
  fi

  # VER-02: core version is not "latest"
  VER_CORE="$(jq -r '.core // "unknown"' "$VER_JSON" 2>/dev/null)"
  if [[ "$VER_CORE" == "latest" ]]; then
    _fail "VER-02: version.json core is 'latest' (must be a real version)"
  elif [[ "$VER_CORE" =~ ^[0-9]{4}\.[0-9]+\.[0-9]+ ]]; then
    _pass "VER-02: version.json core is a real version: $VER_CORE"
  else
    _fail "VER-02: version.json core is unexpected value: '$VER_CORE'"
  fi

  # VER-03: homeassistant.tinker is not "latest"
  VER_TINKER="$(jq -r '.homeassistant.tinker // "unknown"' "$VER_JSON" 2>/dev/null)"
  if [[ "$VER_TINKER" == "latest" ]]; then
    _fail "VER-03: version.json tinker HA is 'latest' (must be a real version)"
  elif [[ "$VER_TINKER" =~ ^[0-9]{4}\.[0-9]+\.[0-9]+ ]]; then
    _pass "VER-03: version.json tinker HA is a real version: $VER_TINKER"
  else
    _fail "VER-03: version.json tinker HA is unexpected value: '$VER_TINKER'"
  fi

  # VER-04: supervisor image uses greenautarky registry (both image and images)
  VER_IMG_SUP="$(jq -r '.image.supervisor // "unknown"' "$VER_JSON" 2>/dev/null)"
  VER_IMGS_SUP="$(jq -r '.images.supervisor // "unknown"' "$VER_JSON" 2>/dev/null)"
  if [[ "$VER_IMG_SUP" == *greenautarky* ]] && [[ "$VER_IMGS_SUP" == *greenautarky* ]]; then
    _pass "VER-04: supervisor image refs both use greenautarky"
  else
    [[ "$VER_IMG_SUP" != *greenautarky* ]] && _fail "VER-04: image.supervisor is NOT greenautarky: $VER_IMG_SUP"
    [[ "$VER_IMGS_SUP" != *greenautarky* ]] && _fail "VER-04: images.supervisor is NOT greenautarky: $VER_IMGS_SUP"
  fi

  # VER-05: core image is the GA ${_RBT_ARCH} build (reversed 2026-09-28 together
  # with REG-02 — upstream stopped building armv7 Core in late 2025, so the
  # stock image is frozen). Both .image.core and .images.core must name
  # ghcr.io/greenautarky/home-assistant-${_RBT_ARCH}. A `.image.core` key may be
  # absent — only assert on refs that are present.
  VER_IMG_CORE="$(jq -r '.image.core // empty' "$VER_JSON" 2>/dev/null)"
  VER_IMGS_CORE="$(jq -r '.images.core // empty' "$VER_JSON" 2>/dev/null)"
  VER05_OK=true
  if [[ -n "$VER_IMGS_CORE" ]]; then
    [[ "$VER_IMGS_CORE" == ghcr.io/greenautarky/home-assistant-${_RBT_ARCH} ]] \
      || { _fail "VER-05: images.core is NOT the GA ${_RBT_ARCH} build: $VER_IMGS_CORE"; VER05_OK=false; }
  else
    _fail "VER-05: images.core missing from version.json"; VER05_OK=false
  fi
  if [[ -n "$VER_IMG_CORE" ]] && [[ "$VER_IMG_CORE" != ghcr.io/greenautarky/home-assistant-${_RBT_ARCH} ]]; then
    _fail "VER-05: image.core is NOT the GA ${_RBT_ARCH} build: $VER_IMG_CORE"; VER05_OK=false
  fi
  $VER05_OK && _pass "VER-05: core image refs are the GA ${_RBT_ARCH} build"

  # VER-06: OTA URL points to greenautarky
  VER_OTA="$(jq -r '.ota // "unknown"' "$VER_JSON" 2>/dev/null)"
  [[ "$VER_OTA" == *greenautarky* ]] \
    && _pass "VER-06: OTA URL points to greenautarky" \
    || _fail "VER-06: OTA URL does NOT point to greenautarky: $VER_OTA"

  # VER-07: Core image digest matches GHCR (not stale cache)
  IMAGES_DIR="$(ls -d ${OUT}/build/hassio-*/images 2>/dev/null | head -n 1 || true)"
  if [[ -d "$IMAGES_DIR" ]] && command -v skopeo >/dev/null 2>&1; then
    # Resolve the ref first and find the tar BY NAME + TAG: the old
    # *homeassistant*.tar glob misses ghcr.io_greenautarky_home-assistant-armv7_*
    # and, with the landingpage tar of the same image beside it, could pick
    # the wrong one.
    CORE_REF="$(jq -r '.images.core // .image.core' "$VER_JSON" 2>/dev/null | sed "s/{machine}/${MACHINE:-$_RBT_MACHINE}/;s/{arch}/${ARCH:-$_RBT_ARCH}/")"
    CORE_TAG="$(jq -r '.homeassistant."'${MACHINE:-$_RBT_MACHINE}'" // .core' "$VER_JSON" 2>/dev/null)"
    CORE_TAR="$(ls "$IMAGES_DIR"/"${CORE_REF//[:\/]/_}_${CORE_TAG}"@*.tar 2>/dev/null | head -n 1 || true)"
    if [[ -n "$CORE_TAR" ]]; then
      # Extract digest from tar filename (format: ...@sha256_XXXX.tar)
      BUILD_DIGEST="$(basename "$CORE_TAR" .tar | grep -oP 'sha256_\K[a-f0-9]+' || true)"
      if [[ -n "$CORE_REF" ]] && [[ -n "$CORE_TAG" ]] && [[ "$CORE_TAG" != "null" ]]; then
        GHCR_DIGEST="$(skopeo inspect $_RBT_SKOPEO_ARCH "docker://${CORE_REF}:${CORE_TAG}" 2>/dev/null | jq -r '.Digest' | sed 's/sha256://' || true)"
        if [[ -n "$BUILD_DIGEST" ]] && [[ -n "$GHCR_DIGEST" ]]; then
          if [[ "$BUILD_DIGEST" == "$GHCR_DIGEST" ]]; then
            _pass "VER-07: Core image digest matches GHCR (fresh)"
          else
            _fail "VER-07: Core image STALE — build digest ${BUILD_DIGEST:0:12} != GHCR ${GHCR_DIGEST:0:12} (cached tar not refreshed)"
          fi
        else
          _skip "VER-07" "could not extract digests (build=$BUILD_DIGEST ghcr=$GHCR_DIGEST)"
        fi
      else
        _skip "VER-07" "could not resolve core image ref from version.json"
      fi
    else
      _skip "VER-07" "no core tar found in $IMAGES_DIR"
    fi
  else
    _skip "VER-07" "skopeo not available or no images dir"
  fi

  # VER-08 — REMOVED (V1.2-clean T3): the greenautarky/frontend fork is
  # retired, so there is no GA frontend SHA to track against a fork HEAD.
  # Stock Core ships the stock home-assistant-frontend inside its own image;
  # that the Core image contains a built frontend is asserted by BLD-FE-01.

  # VER-09: Supervisor image digest matches GHCR (not stale cache)
  if [[ -d "$IMAGES_DIR" ]] && command -v skopeo >/dev/null 2>&1; then
    SUP_TAR="$(ls "$IMAGES_DIR"/*hassio-supervisor*.tar 2>/dev/null | head -n 1 || true)"
    if [[ -n "$SUP_TAR" ]]; then
      SUP_BUILD_DIGEST="$(basename "$SUP_TAR" .tar | grep -oP 'sha256_\K[a-f0-9]+' || true)"
      SUP_REF="$(jq -r '.images.supervisor // .image.supervisor' "$VER_JSON" 2>/dev/null | sed "s/{arch}/${ARCH:-$_RBT_ARCH}/")"
      SUP_TAG="$(jq -r '.supervisor' "$VER_JSON" 2>/dev/null)"
      if [[ -n "$SUP_REF" ]] && [[ -n "$SUP_TAG" ]] && [[ "$SUP_TAG" != "null" ]]; then
        SUP_GHCR_DIGEST="$(skopeo inspect $_RBT_SKOPEO_ARCH "docker://${SUP_REF}:${SUP_TAG}" 2>/dev/null | jq -r '.Digest' | sed 's/sha256://' || true)"
        if [[ -n "$SUP_BUILD_DIGEST" ]] && [[ -n "$SUP_GHCR_DIGEST" ]]; then
          if [[ "$SUP_BUILD_DIGEST" == "$SUP_GHCR_DIGEST" ]]; then
            _pass "VER-09: Supervisor image digest matches GHCR (fresh)"
          else
            _fail "VER-09: Supervisor STALE — build ${SUP_BUILD_DIGEST:0:12} != GHCR ${SUP_GHCR_DIGEST:0:12}"
          fi
        else
          _skip "VER-09" "could not extract supervisor digests"
        fi
      else
        _skip "VER-09" "could not resolve supervisor image ref"
      fi
    else
      _skip "VER-09" "no supervisor tar found"
    fi
  else
    _skip "VER-09" "skopeo not available or no images dir"
  fi

  # VER-10: every pinned add-on is actually IN the image, and not stale.
  #
  # This used to be inline and it could not fail in the two cases that matter.
  # It globbed the pin's SLUG for the tar, and a miss counted as SKIP while the
  # summary still printed a pass line — so `sonoff_dongle_flasher` had never
  # been checked on any bake (pin key uses underscores, the tar is
  # `…sonoff-dongle-flasher-armv7…` with dashes, which neither the glob nor its
  # `grep -i` fallback can match), and a pin whose image was never fetched read
  # as "skipped" rather than as the missing bake it is.
  #
  # The logic moved to scripts/check-baked-addon-images.sh so that
  # tests/gates/baked_addon_images/selftest.sh can drive the LIVE code on every
  # pull request instead of a copy of it. It derives the tar name from the pinned
  # image reference — exact, not a glob — and treats a missing tar as fatal while
  # an unreachable registry stays a counted UNVERIFIED.
  ADDON_JSON="${BR2EXT_NETBIRD:-/build/buildroot-external}/package/hassio/addon-images.json"
  if [[ -n "$_RBT_PINS_REL" ]]; then
    # non-iHost board: its own pin file, from the source root (same derivation as VER10_SRC)
    for _pr in /build "${OUT}/.." "$(dirname "$0")/../.."; do
      [[ -f "${_pr}/${_RBT_PINS_REL}" ]] && { ADDON_JSON="$(cd "$_pr" && pwd)/${_RBT_PINS_REL}"; break; }
    done
  fi

  # $SRC is only defined further down in this script, so the source root is
  # resolved locally — the same three-way derivation BLD_FE_SRC uses below.
  # Reaching for $SRC here would abort the whole suite under `set -u`.
  VER10_SRC=""
  if [[ -d "/build/scripts" ]]; then
    VER10_SRC="/build"
  elif [[ -d "${OUT}/../scripts" ]]; then
    VER10_SRC="$(cd "${OUT}/.." && pwd)"
  elif [[ -d "$(dirname "$0")/../../scripts" ]]; then
    VER10_SRC="$(cd "$(dirname "$0")/../.." && pwd)"
  fi
  VER10_CHECKER="${VER10_SRC:+${VER10_SRC}/scripts/check-baked-addon-images.sh}"

  if [[ ! -d "$IMAGES_DIR" ]] || [[ ! -f "$ADDON_JSON" ]]; then
    # Nothing was built, so there is nothing to be absent from. This is the
    # source-only run and a skip is the honest verdict.
    _skip "VER-10" "no images dir or no addon-images.json — source-only run"
  elif [[ -z "$VER10_CHECKER" ]] || [[ ! -x "$VER10_CHECKER" ]]; then
    # A built image WITH no checker is the gate rotting, not a reason to be
    # quiet: skipping here would restore exactly the silent pass this replaced.
    _fail "VER-10: images were built but scripts/check-baked-addon-images.sh was not found or is not executable (looked under '${VER10_SRC:-<unresolved>}')"
  else
    # Status read from the command itself, not from behind a pipe — a pipe
    # reports the pipe's status, which is how a gate looks green while failing.
    VER10_OUT="$("$VER10_CHECKER" --images-dir "$IMAGES_DIR" --pins "$ADDON_JSON" \
                                  --arch "${ARCH:-$_RBT_ARCH}" 2>&1)"
    VER10_RC=$?
    VER10_SUMMARY="$(printf '%s\n' "$VER10_OUT" | grep -E '^baked add-on images:' || true)"
    if [[ "$VER10_RC" -eq 0 ]]; then
      _pass "VER-10: ${VER10_SUMMARY:-all pinned add-ons baked}"
    else
      printf '%s\n' "$VER10_OUT" | sed 's/^/        /'
      _fail "VER-10: ${VER10_SUMMARY:-a pinned add-on is not in the image} (rc=${VER10_RC})"
    fi
  fi

  # VER-12: EVERY baked image declares the board's platform (os/arch/variant). BOSv1.6.0-rc4 baked
  # the Core as linux/arm without variant v7 (an old skopeo in the download cache path dropped it);
  # the Supervisor then removed and re-pulled the baked Core on first boot (Odoo #1637). The checker
  # pins the expectation per arch and fails closed on zero/unreadable archives; its selftest is
  # tests/gates/baked_image_platforms/selftest.sh. Status read from the command, not from a pipe.
  VER12_CHECKER="${VER10_SRC:+${VER10_SRC}/scripts/check-baked-image-platforms.sh}"
  if [[ ! -d "$IMAGES_DIR" ]]; then
    _skip "VER-12" "no images dir — source-only run"
  elif [[ -z "$VER12_CHECKER" ]] || [[ ! -x "$VER12_CHECKER" ]]; then
    _fail "VER-12: images were built but scripts/check-baked-image-platforms.sh was not found or is not executable (looked under '${VER10_SRC:-<unresolved>}')"
  else
    VER12_OUT="$("$VER12_CHECKER" --images-dir "$IMAGES_DIR" --arch "${ARCH:-$_RBT_ARCH}" 2>&1)"
    VER12_RC=$?
    VER12_SUMMARY="$(printf '%s\n' "$VER12_OUT" | grep -E '^baked image platforms:' || true)"
    if [[ "$VER12_RC" -eq 0 ]]; then
      _pass "VER-12: ${VER12_SUMMARY}"
    else
      printf '%s\n' "$VER12_OUT" | sed 's/^/        /'
      _fail "VER-12: a baked image does not declare the board's platform (${VER12_SUMMARY:-rc=${VER12_RC}})"
    fi
  fi

  # VER-13: the baked images are UNPACKED in data.ext4 (containerd snapshot store not empty, one
  # committed snapshot per distinct layer chain of the baked archives). BOSv1.6.0-rc13 baked them
  # compressed-only; every device unpacked on first boot (Core ~9 min, Odoo #2067). scripts/
  # check-baked-snapshots.sh reads the finished data.ext4 with debugfs (no mount); its mode is
  # GA_SNAPSHOT_GATE_MODE (default enforce). Selftest:
  # tests/gates/baked_snapshots/selftest.sh. Status read from the command, not from a pipe.
  VER13_CHECKER="${VER10_SRC:+${VER10_SRC}/scripts/check-baked-snapshots.sh}"
  VER13_DATA="${OUT}/images/data.ext4"
  # A real bake (images/build.log exists: the Buildroot build writes it, seen in the rc1 bake log; the matrix fixtures do not) MUST have produced data.ext4: a
  # missing one there is a failure, never a skip. Only a source-only / fixture run may skip.
  if [[ -d "$IMAGES_DIR" ]] && [[ ! -f "$VER13_DATA" ]] \
     && [[ -f "${OUT}/images/build.log" ]]; then
    _fail "VER-13: this is a real bake output (${OUT}/images/build.log exists) but ${VER13_DATA} is missing — the unpack check cannot run"
  elif [[ ! -d "$IMAGES_DIR" ]] || [[ ! -f "$VER13_DATA" ]]; then
    _skip "VER-13" "no images dir or no data.ext4, and no real-bake marker — source-only/fixture run"
  elif [[ -z "$VER13_CHECKER" ]] || [[ ! -x "$VER13_CHECKER" ]]; then
    _fail "VER-13: data.ext4 was built but scripts/check-baked-snapshots.sh was not found or is not executable (looked under '${VER10_SRC:-<unresolved>}')"
  else
    VER13_OUT="$("$VER13_CHECKER" --data-img "$VER13_DATA" --images-dir "$IMAGES_DIR" 2>&1)"
    VER13_RC=$?
    VER13_SUMMARY="$(printf '%s\n' "$VER13_OUT" | grep -E '^baked snapshots:' || true)"
    if [[ "$VER13_RC" -eq 0 ]] && ! printf '%s\n' "$VER13_OUT" | grep -q 'REPORT-ONLY'; then
      _pass "VER-13: ${VER13_SUMMARY}"
    elif [[ "$VER13_RC" -eq 0 ]]; then
      printf '%s\n' "$VER13_OUT" | sed 's/^/        /'
      echo -e "${YELLOW}  WARN${RESET}  VER-13: REPORT-ONLY, the baked images are NOT unpacked (${VER13_SUMMARY})"
    else
      printf '%s\n' "$VER13_OUT" | sed 's/^/        /'
      _fail "VER-13: the baked images are not unpacked in data.ext4 (${VER13_SUMMARY:-rc=${VER13_RC}})"
    fi
  fi

  # VER-14: the BUILT updater.json in data.ext4 carries every version + image of version.json (the five
  # plugins always; Supervisor and Core when baked). SRC-06 only greps the generator's source and passed
  # on rc1 while the real seed was Core-only. scripts/check-baked-updater.sh reads /supervisor/updater.json
  # from the finished data.ext4; selftest tests/gates/baked_updater/selftest.sh. Real bake (build.log
  # present) without data.ext4 or version.json = FAIL, not skip.
  VER14_CHECKER="${VER10_SRC:+${VER10_SRC}/scripts/check-baked-updater.sh}"
  VER14_VJ="$(dirname "${IMAGES_DIR:-/nonexistent/x}")/version.json"
  if [[ -d "$IMAGES_DIR" ]] && { [[ ! -f "$VER13_DATA" ]] || [[ ! -f "$VER14_VJ" ]]; } && [[ -f "${OUT}/images/build.log" ]]; then
    _fail "VER-14: this is a real bake output (${OUT}/images/build.log exists) but ${VER13_DATA} or ${VER14_VJ} is missing — the updater.json check cannot run"
  elif [[ ! -d "$IMAGES_DIR" ]] || [[ ! -f "$VER13_DATA" ]] || [[ ! -f "$VER14_VJ" ]]; then
    _skip "VER-14" "no images dir, data.ext4 or version.json, and no real-bake marker — source-only/fixture run"
  elif [[ -z "$VER14_CHECKER" ]] || [[ ! -x "$VER14_CHECKER" ]]; then
    _fail "VER-14: data.ext4 was built but scripts/check-baked-updater.sh was not found or is not executable (looked under '${VER10_SRC:-<unresolved>}')"
  else
    VER14_OUT="$("$VER14_CHECKER" --data-img "$VER13_DATA" --version-json "$VER14_VJ" --images-dir "$IMAGES_DIR" 2>&1)"
    VER14_RC=$?
    VER14_SUMMARY="$(printf '%s\n' "$VER14_OUT" | grep -E '^baked updater.json:' || true)"
    if [[ "$VER14_RC" -eq 0 ]]; then
      _pass "VER-14: ${VER14_SUMMARY}"
    else
      printf '%s\n' "$VER14_OUT" | sed 's/^/        /'
      _fail "VER-14: the built updater.json does not carry version.json (${VER14_SUMMARY:-rc=${VER14_RC}})"
    fi
  fi

  # GAMCAP-01: the BAKED ga_manager carries what this OS relies on it for.
  # BOSv1.4.0-rc2 shipped a ga_manager that configured nothing for Home
  # Assistant Core's InfluxDB integration, so Core wrote nothing into the
  # device-local ga_homeassistant_db (the database the heating add-ons read room
  # temperatures from). The fix is ga_manager's `ha_influxdb` reconciler
  # (0.221.0). The checker reads the pin AND the ga_manager image tar the bake
  # wrote — layers in manifest order, whiteouts honoured — and compares the
  # image's own version with the pin. Expectations are pinned constants in the
  # script; tests/gates/ga_manager_capabilities/selftest.sh drives it red and
  # green on every PR. Prefix GAMCAP-, not VER-: it is an artefact check, and a
  # source-only run (no images) still prints the pin verdict without counting
  # it towards the PR gate.
  GAMCAP_CHECKER="${VER10_SRC:+${VER10_SRC}/scripts/check-ga-manager-capabilities.py}"
  if [[ -z "$GAMCAP_CHECKER" ]] || [[ ! -f "$GAMCAP_CHECKER" ]]; then
    _fail "GAMCAP-01: scripts/check-ga-manager-capabilities.py not found (looked under '${VER10_SRC:-<unresolved>}')"
  elif [[ ! -f "$ADDON_JSON" ]]; then
    _skip "GAMCAP-01" "no addon-images.json at $ADDON_JSON"
  else
    GAMCAP_ARGS=(--pins "$ADDON_JSON" --arch "${ARCH:-$_RBT_ARCH}")
    [[ -d "$IMAGES_DIR" ]] && GAMCAP_ARGS+=(--images-dir "$IMAGES_DIR")
    # Status from the command itself, never from behind a pipe.
    # The build container has no zstd on PATH; Buildroot's host tools (built in this very
    # bake) have one. Appended, so a zstd on PATH still wins.
    GAMCAP_OUT="$(PATH="$PATH:${OUT}/host/bin" python3 "$GAMCAP_CHECKER" "${GAMCAP_ARGS[@]}" 2>&1)"
    GAMCAP_RC=$?
    printf '%s\n' "$GAMCAP_OUT" | sed 's/^/        /'
    if [[ "$GAMCAP_RC" -eq 0 ]] && [[ -d "$IMAGES_DIR" ]]; then
      _pass "GAMCAP-01: baked ga_manager carries the Core-InfluxDB convergence (artefact + pin)"
    elif [[ "$GAMCAP_RC" -eq 0 ]]; then
      _skip "GAMCAP-01" "pin ok; no images dir — artefact not inspected (source-only run)"
    else
      _fail "GAMCAP-01: baked ga_manager lacks a capability this OS relies on (rc=${GAMCAP_RC})"
    fi
  fi

  # VER-11: Core image io.hass.version label matches version.json tag.
  # V1.2-clean: this stays meaningful for STOCK Core — a wrong/`latest`
  # label still loops the Supervisor. The old ga-frontend-version-file
  # gate is dropped (the GA frontend fork is retired — T3); the check now
  # depends only on the built Core image tar.
  # _image_config_json TAR -- the image config JSON of an image archive, for both
  # formats the bake can write: docker-archive (manifest.json -> .[0].Config; the
  # 16.x line and any digest-named file reused from an older download cache) and
  # OCI layout (HAOS 18.x skopeo oci-archive: index.json -> image manifest ->
  # .config.digest -> blobs/<alg>/<hex>). Prints nothing when neither parses.
  _image_config_json() {
    local t="$1" cfg dg
    cfg="$(tar -xOf "$t" manifest.json 2>/dev/null | jq -r '.[0].Config // empty' 2>/dev/null || true)"
    if [[ -n "$cfg" ]]; then tar -xOf "$t" "$cfg" 2>/dev/null; return; fi
    dg="$(tar -xOf "$t" index.json 2>/dev/null | jq -r 'if (.manifests|length)==1 then .manifests[0].digest else empty end' 2>/dev/null || true)"
    [[ "$dg" =~ ^sha256:[a-f0-9]{64}$ ]] || return 0
    dg="$(tar -xOf "$t" "blobs/sha256/${dg#sha256:}" 2>/dev/null | jq -r '.config.digest // empty' 2>/dev/null || true)"
    [[ "$dg" =~ ^sha256:[a-f0-9]{64}$ ]] || return 0
    tar -xOf "$t" "blobs/sha256/${dg#sha256:}" 2>/dev/null
  }

  if [[ -d "$IMAGES_DIR" ]]; then
    # By image name + tag (see VER-07): *homeassistant*.tar never matched the
    # GA armv7 image, so this check skipped instead of running.
    CORE_REF_V11="$(jq -r '.images.core // .image.core' "$VER_JSON" 2>/dev/null | sed "s/{machine}/${MACHINE:-$_RBT_MACHINE}/;s/{arch}/${ARCH:-$_RBT_ARCH}/")"
    CORE_TAG_V11="$(jq -r '.homeassistant."'${MACHINE:-$_RBT_MACHINE}'" // .core' "$VER_JSON" 2>/dev/null)"
    CORE_TAR_V11="$(ls "$IMAGES_DIR"/"${CORE_REF_V11//[:\/]/_}_${CORE_TAG_V11}"@*.tar 2>/dev/null | head -n 1 || true)"
    if [[ -n "$CORE_TAR_V11" ]]; then
      CONFIG_JSON_V11="$(_image_config_json "$CORE_TAR_V11")"
      if [[ -n "$CONFIG_JSON_V11" ]]; then
        LABEL_VERSION=$(printf '%s' "$CONFIG_JSON_V11" | jq -r '.config.Labels."io.hass.version" // "unknown"' || true)
        EXPECTED_VERSION="$(jq -r '.homeassistant."'${MACHINE:-$_RBT_MACHINE}'" // .core' "$VER_JSON" 2>/dev/null)"
        if [[ "$LABEL_VERSION" == "$EXPECTED_VERSION" ]]; then
          _pass "VER-11: Core io.hass.version label ($LABEL_VERSION) matches version.json"
        elif [[ "$LABEL_VERSION" == "latest" ]]; then
          _fail "VER-11: Core io.hass.version is 'latest' — MUST be a pinned version"
        else
          _fail "VER-11: Core io.hass.version ($LABEL_VERSION) != version.json ($EXPECTED_VERSION)"
        fi
      else
        # A Core tar that is there but unreadable is a finding, not a skip: the
        # label is what keeps the Supervisor from looping on a wrong Core.
        _fail "VER-11: cannot read the image config of $(basename "$CORE_TAR_V11") (neither docker-archive manifest.json nor an OCI index.json -> manifest -> config)"
      fi
    else
      # The images dir exists, so this is a full build: a missing Core tar is
      # a finding, not a reason to skip.
      _fail "VER-11: no Core tar for ${CORE_REF_V11}:${CORE_TAG_V11} in $IMAGES_DIR"
    fi
  else
    _skip "VER-11" "core images dir not available (full build needed)"
  fi

  # VER-12 — REMOVED (V1.2-clean T3): "frontend build date < 7 days old"
  # tracked the freshness of the greenautarky/frontend fork's CI build via
  # the ga-frontend-version file. The fork is retired and that file is gone;
  # stock home-assistant-frontend ships pinned inside stock Core, and its
  # version is covered by VER-11's io.hass.version label check.

else
  _skip "BLD: version.json" "only present after full build"
fi

echo ""
echo "--- Registry consistency ---"

# The Supervisor launcher. HAOS 18.x names it haos-supervisor (16.x: hassos-
# supervisor). The image must carry it: a missing launcher is a FAIL, not a
# skip -- 7 checks below were skipped, unnoticed, on the first 18.3 build
# because they looked for the old name.
HSUP="${TARGET}/usr/sbin/haos-supervisor"

# _sup_image_is_ga FILE -- true when the launcher pulls the Supervisor from the
# GA registry. The 18.x launcher names the registry once
# (GA_SUPERVISOR_REGISTRY="ghcr.io/greenautarky") and builds
# SUPERVISOR_IMAGE="${GA_SUPERVISOR_REGISTRY}/<arch>-hassio-supervisor" from it;
# a literal ghcr.io/greenautarky/ image is accepted too. A registry variable
# that does not resolve to the GA registry is NOT GA.
_sup_image_is_ga() {
  local _f="$1" _line _reg
  _line="$(grep -E '^[[:space:]]*SUPERVISOR_IMAGE=' "$_f" 2>/dev/null | head -n 1)"
  [[ -n "$_line" ]] || return 1
  if [[ "$_line" =~ SUPERVISOR_IMAGE=\"ghcr\.io/greenautarky/ ]]; then
    return 0
  fi
  if [[ "$_line" =~ SUPERVISOR_IMAGE=\"\$\{([A-Z_]+)\}/ ]]; then
    _reg="$(sed -nE "s/^${BASH_REMATCH[1]}=\"([^\"]+)\"[[:space:]]*$/\\1/p" "$_f" | head -n 1)"
    [[ "$_reg" == "ghcr.io/greenautarky" ]] && return 0
  fi
  return 1
}

# REG-04: haos-supervisor uses greenautarky image
if [[ -f "$HSUP" ]]; then
  _sup_image_is_ga "$HSUP" \
    && _pass "REG-04: haos-supervisor SUPERVISOR_IMAGE is greenautarky" \
    || _fail "REG-04: haos-supervisor SUPERVISOR_IMAGE is NOT greenautarky"

  # REG-05: fallback URL uses greenautarky
  grep -q 'greenautarky/haos-version' "$HSUP" \
    && _pass "REG-05: haos-supervisor fallback URL is greenautarky" \
    || _fail "REG-05: haos-supervisor fallback URL is NOT greenautarky"

  # REG-06: no oliverc7 or iHost-Open-Source references
  if grep -qE 'oliverc7|iHost-Open-Source' "$HSUP" 2>/dev/null; then
    _fail "REG-06: haos-supervisor has stale upstream refs"
  else
    _pass "REG-06: haos-supervisor has no stale upstream refs"
  fi
else
  _missing_in_image "REG-04/05/06" "${HSUP} missing -- the Supervisor launcher is not in the image"
fi

# REG-07: Supervisor image tar uses greenautarky (only after full build)
SUP_TAR="$(ls "${OUT}/build/hassio-1.0.0/images/"*hassio-supervisor* 2>/dev/null | head -1)"
if [[ -n "$SUP_TAR" ]]; then
  [[ "$SUP_TAR" == *greenautarky* ]] \
    && _pass "REG-07: Supervisor tar is greenautarky: $(basename "$SUP_TAR")" \
    || _fail "REG-07: Supervisor tar is NOT greenautarky: $(basename "$SUP_TAR")"
else
  _skip "REG-07: Supervisor tar" "only present after full build"
fi

# BLD-FE: V1.2-clean — the greenautarky/frontend fork is RETIRED (T3).
# The GA onboarding wizard no longer rides inside the Core image; it is a
# `greenautarky_site` custom_component. The "vendor it into the
# ga_manager addon image" plan was DROPPED (T4, commit 0d2c65ff3): the
# ga_manager Dockerfile's clone of the private ha-greenautarky-onboarding
# repo had no build credentials and was removed. The component now ships
# inside the OS rootfs-overlay and is placed at runtime by ga-bootstrap.
# So the two checks here are:
#   BLD-FE-01 — stock Core image carries a built STOCK frontend (catches a
#               broken/empty Core image — the only frontend assertion the
#               OS repo can still make about Core).
#   BLD-FE-02 — the greenautarky_site custom_component is present in
#               the OS rootfs-overlay (source-tree check, not an image tar).
echo ""
echo "--- Frontend (V1.2-clean: stock Core + onboarding in OS overlay) ---"

# Helper: collect all layer tars from a docker/OCI archive.
#   1. <hash>/layer.tar       (OCI legacy directory layout)
#   2. blobs/sha256/<hash>    (OCI content-addressable)
#   3. <hash>.tar             (Docker save flat format)
_layer_list() { tar -tf "$1" 2>/dev/null | grep -E 'layer\.tar$|^blobs/|^[a-f0-9]{64}\.tar$' || true; }
# Helper: true if any layer in archive $1 contains a path matching regex $2.
_archive_contains() {
  local arch_tar="$1" rx="$2" layer
  for layer in $(_layer_list "$arch_tar"); do
    # gzip -dcf: OCI layers (HAOS 18.x oci-archive) are gzip blobs and `tar -tf -`
    # does not sniff compression on a pipe (it lists nothing, so every path would
    # read as "absent"); docker-archive layers are plain tars and pass through.
    if tar -xf "$arch_tar" --to-stdout "$layer" 2>/dev/null | gzip -dcf 2>/dev/null | tar -tf - 2>/dev/null | grep -qE "$rx"; then
      return 0
    fi
  done
  return 1
}

# BLD-FE-01: stock Core image contains a built stock frontend.
CORE_TAR="$(ls "${OUT}/build/hassio-1.0.0/images/"*homeassistant* 2>/dev/null | head -1)"
if [[ -n "$CORE_TAR" ]]; then
  # The stock home-assistant-frontend wheel installs into the hass_frontend
  # package; its built SPA shell is index.html under hass_frontend/.
  if _archive_contains "$CORE_TAR" 'hass_frontend/.*index\.html$|hass_frontend/frontend_'; then
    _pass "BLD-FE-01: Core image contains a built stock frontend (hass_frontend)"
  else
    _fail "BLD-FE-01: Core image does NOT contain a built stock frontend (hass_frontend missing)"
  fi
else
  _skip "BLD-FE-01: stock frontend in Core image" "only present after full build"
fi

# BLD-FE-02: greenautarky_site custom_component ships inside the OS
# rootfs-overlay (T4, commit 0d2c65ff3). The OS bakes it into the read-only
# rootfs at /usr/share/ga/custom_components/greenautarky_site/;
# ga-bootstrap stages it to /share at runtime and ga_manager's converge
# worker copies it into /config/custom_components. This is a source-tree
# check (the overlay is part of the OS repo), so it does NOT need a full
# build — but it does need the source tree, which is resolved here because
# the SRC variable is only defined further down in the script.
BLD_FE_SRC=""
if [[ -d "/build/buildroot-external" ]]; then
  BLD_FE_SRC="/build"
elif [[ -d "${OUT}/../buildroot-external" ]]; then
  BLD_FE_SRC="$(cd "${OUT}/.." && pwd)"
elif [[ -d "$(dirname "$0")/../../buildroot-external" ]]; then
  BLD_FE_SRC="$(cd "$(dirname "$0")/../.." && pwd)"
fi
# BLD-BC-01/02: board components (components_<board>:, Odoo #2187) are in THIS
# board's image at the pinned version, and no other board's components are. Reads
# the blocks with the same reader as sync-components.sh and the ga_build pre-flight.
if [[ -n "$BLD_FE_SRC" && -f "${BLD_FE_SRC}/scripts/lib/ga-components.sh" && -d "${TARGET}/usr/share/ga" ]]; then
  # tree-paths.sh is already loaded at the top of this script (the lib needs it)
  # shellcheck source=../../scripts/lib/ga-components.sh
  . "${BLD_FE_SRC}/scripts/lib/ga-components.sh"
  while IFS= read -r _bc_line; do
    case "$_bc_line" in
      PASS*) _pass "BLD-BC: ${_bc_line#PASS }" ;;
      FAIL*) _fail "BLD-BC: ${_bc_line#FAIL }" ;;
    esac
  done < <(ga_board_components_image_check "${BLD_FE_SRC}/version.yaml" "$TARGET" "${GA_BOARD:-ihost}")
else
  _skip "BLD-BC: board components in the image" "needs the source tree and a built rootfs"
fi

if [[ -n "$BLD_FE_SRC" ]]; then
  GA_ONBOARD_DIR="${BLD_FE_SRC}/buildroot-external/rootfs-overlay/usr/share/ga/custom_components/greenautarky_site"
  if [[ -f "${GA_ONBOARD_DIR}/__init__.py" ]] && [[ -f "${GA_ONBOARD_DIR}/manifest.json" ]]; then
    # Also sanity-check the manifest declares the expected domain so a
    # stray empty/wrong directory cannot pass this test.
    if jq -e '.domain == "greenautarky_site"' "${GA_ONBOARD_DIR}/manifest.json" >/dev/null 2>&1; then
      _pass "BLD-FE-02: greenautarky_site custom_component present in OS rootfs-overlay"
    else
      _fail "BLD-FE-02: greenautarky_site manifest.json present but domain is wrong/missing"
    fi
  else
    _fail "BLD-FE-02: greenautarky_site custom_component MISSING from OS rootfs-overlay (expected __init__.py + manifest.json under ${GA_ONBOARD_DIR})"
  fi
else
  _skip "BLD-FE-02: onboarding component in OS overlay" "source tree (buildroot-external) not found"
fi

# BLD-FE-03: the vendored wizard must be able to LOAD, not merely be present.
#
# BLD-FE-02 above asks whether the component is there and declares the right
# domain. On 2026-09-14 all of that was true and the wizard still rendered a
# blank page on a freshly flashed device: the vendored JS bundle had been built
# from a pre-rename tree, so it requested the component's retired static mount
# and its retired REST namespace and every one of those requests 404'd. The same
# artifact carried the frontend build's placeholder version — a hand-run dev
# build vendored into a release — and an earlier one shipped two entry bundles
# per flavour, the live one plus a stale orphan that made every grep over the
# artifact answer about the wrong file.
#
# Presence is not wiring. The logic lives in scripts/check-vendored-site-bundle.sh
# rather than inline here so that tests/gates/vendored_site_bundle/selftest.sh
# can drive the LIVE code over scratch fixtures on every pull request — the
# component is pulled from GHCR at build time and is absent in CI, so without
# that self-test this check would only ever be exercised on the builder.
#
# It compares two declarations that already sit in the same vendored tree (the
# component's URL_BASE and route declarations vs. what the shipped assets ask
# for), so there is no expectation written down in this repository that a wrong
# artifact could satisfy. Zero coverage is a failure inside the checker, not a
# quiet pass.
if [[ -n "$BLD_FE_SRC" ]] && [[ -d "${GA_ONBOARD_DIR:-}" ]]; then
  VSB_CHECKER="${BLD_FE_SRC}/scripts/check-vendored-site-bundle.sh"
  if [[ ! -x "$VSB_CHECKER" ]]; then
    # The component is here and the checker is not: that is the gate rotting,
    # and skipping would restore exactly the silence this was written against.
    _fail "BLD-FE-03: greenautarky_site is vendored but scripts/check-vendored-site-bundle.sh was not found or is not executable (looked at ${VSB_CHECKER})"
  else
    # Status read from the command itself, never from behind a pipe — a pipe
    # reports the pipe's status, which is how a gate looks green while failing.
    VSB_OUT="$("$VSB_CHECKER" --component-dir "$GA_ONBOARD_DIR" --quiet 2>&1)"
    VSB_RC=$?
    VSB_SUMMARY="$(printf '%s\n' "$VSB_OUT" | grep -E '^vendored site bundle:' || true)"
    if [[ "$VSB_RC" -eq 0 ]] && [[ -n "$VSB_SUMMARY" ]]; then
      _pass "BLD-FE-03: ${VSB_SUMMARY}"
    elif [[ -z "$VSB_SUMMARY" ]]; then
      # No summary line means the checker changed shape or died before it could
      # report its coverage. Either way nothing was proven.
      printf '%s\n' "$VSB_OUT" | sed 's/^/        /'
      _fail "BLD-FE-03: the vendored-bundle checker printed no coverage summary (rc=${VSB_RC}) — nothing was proven"
    else
      printf '%s\n' "$VSB_OUT" | sed 's/^/        /'
      _fail "BLD-FE-03: the vendored wizard bundle contradicts what the component serves — ${VSB_SUMMARY} (rc=${VSB_RC})"
    fi
  fi
elif [[ -n "$BLD_FE_SRC" ]]; then
  # BLD-FE-02 already FAILs on a missing component; reporting the same root
  # cause twice turns one defect into two findings.
  _skip "BLD-FE-03: vendored wizard bundle" "greenautarky_site not vendored — BLD-FE-02 owns that failure"
else
  _skip "BLD-FE-03: vendored wizard bundle" "source tree (buildroot-external) not found"
fi

# BLD-FB-01..04: ga_frontend_bundle (de-HACS Lovelace cards) also ships inside
# the OS rootfs-overlay (see ga-frontend-bundle + VENDORED.md). Stateless
# integration: converge places it and activates it via the configuration.yaml
# enable-list — a config_flow here would deadlock (it can't self-bootstrap), so
# the manifest MUST NOT set config_flow. The vendored card .js files are baked
# in; assert cards.json and the files agree so an incomplete vendor.py run can't
# silently ship an empty/partial bundle. Reuses $BLD_FE_SRC resolved above.
if [[ -n "$BLD_FE_SRC" ]]; then
  GA_FB_DIR="${BLD_FE_SRC}/buildroot-external/rootfs-overlay/usr/share/ga/custom_components/ga_frontend_bundle"
  GA_FB_MANIFEST="${GA_FB_DIR}/manifest.json"
  if [[ -f "${GA_FB_DIR}/__init__.py" ]] && [[ -f "$GA_FB_MANIFEST" ]]; then
    if jq -e '.domain == "ga_frontend_bundle"' "$GA_FB_MANIFEST" >/dev/null 2>&1; then
      _pass "BLD-FB-01: ga_frontend_bundle custom_component present in OS rootfs-overlay"
    else
      _fail "BLD-FB-01: ga_frontend_bundle manifest.json present but domain wrong/missing"
    fi

    # BLD-FB-02: must be a stateless yaml integration (no config_flow).
    if jq -e '.config_flow == true' "$GA_FB_MANIFEST" >/dev/null 2>&1; then
      _fail "BLD-FB-02: ga_frontend_bundle manifest sets config_flow:true — must be a stateless yaml integration (would deadlock activation)"
    else
      _pass "BLD-FB-02: ga_frontend_bundle is a stateless yaml integration (no config_flow)"
    fi

    # BLD-FB-03/04: cards.json and the vendored files must agree.
    GA_FB_CARDS="${GA_FB_DIR}/community/cards.json"
    if [[ -f "$GA_FB_CARDS" ]]; then
      fb_n="$(jq '.cards | length' "$GA_FB_CARDS" 2>/dev/null || echo 0)"
      fb_missing=0
      while IFS= read -r rel; do
        [[ -n "$rel" ]] || continue
        [[ -f "${GA_FB_DIR}/community/${rel}" ]] || { fb_missing=$((fb_missing+1)); echo "         missing: community/${rel}"; }
      done < <(jq -r '.cards[] | .id + "/" + .file' "$GA_FB_CARDS" 2>/dev/null)
      if [[ "$fb_n" -gt 0 ]] && [[ "$fb_missing" -eq 0 ]]; then
        _pass "BLD-FB-03: all ${fb_n} ga_frontend_bundle card files present on disk"
      else
        _fail "BLD-FB-03: ga_frontend_bundle has ${fb_missing} missing card file(s) (cards.json lists ${fb_n}) — incomplete vendor?"
      fi

      fb_orphans=0
      for d in "${GA_FB_DIR}/community/"*/; do
        [[ -d "$d" ]] || continue
        id="$(basename "$d")"
        jq -e --arg id "$id" 'any(.cards[]; .id == $id)' "$GA_FB_CARDS" >/dev/null 2>&1 \
          || { fb_orphans=$((fb_orphans+1)); echo "         orphan dir not in cards.json: community/${id}"; }
      done
      [[ "$fb_orphans" -eq 0 ]] \
        && _pass "BLD-FB-04: no orphan ga_frontend_bundle card dirs (cards.json matches disk)" \
        || _fail "BLD-FB-04: ${fb_orphans} orphan card dir(s) not listed in cards.json"
    else
      _fail "BLD-FB-03/04: ga_frontend_bundle community/cards.json MISSING (run scripts/vendor.py)"
    fi
  else
    _fail "BLD-FB-01: ga_frontend_bundle custom_component MISSING from OS rootfs-overlay (expected __init__.py + manifest.json under ${GA_FB_DIR})"
  fi
else
  _skip "BLD-FB-01..04: ga_frontend_bundle in OS overlay" "source tree (buildroot-external) not found"
fi

# =========================================================================
# Device tree verification
# Compares the patched device tree against a known-good reference to catch
# silent patch failures (fuzz, offset, dropped hunks)
# =========================================================================
echo ""
echo "--- Device tree verification ---"

DTSI_EXPECTED=""
DTSI_ACTUAL=""

# Find the reference file
for ref_dir in "${SRC:-}/tests/ga_tests/build/reference" "$(dirname "$0")/build/reference"; do
  if [[ -f "${ref_dir}/rv1126-sonoff-ihost.dtsi.expected" ]]; then
    DTSI_EXPECTED="${ref_dir}/rv1126-sonoff-ihost.dtsi.expected"
    break
  fi
done

# Find the patched dtsi in the build output
DTSI_ACTUAL="${OUT}/build/linux-6.12.51/arch/arm/boot/dts/rockchip/rv1126-sonoff-ihost.dtsi"
# Fall back to other kernel versions
if [[ ! -f "$DTSI_ACTUAL" ]]; then
  DTSI_ACTUAL="$(ls "${OUT}"/build/linux-*/arch/arm/boot/dts/rockchip/rv1126-sonoff-ihost.dtsi 2>/dev/null | head -1)"
fi

if [[ -z "$DTSI_EXPECTED" ]]; then
  _skip "DT-01: Device tree reference comparison" "reference file not found"
elif [[ -z "$DTSI_ACTUAL" ]] || [[ ! -f "$DTSI_ACTUAL" ]]; then
  _skip "DT-01: Device tree reference comparison" "patched dtsi not found (linux not built yet)"
else
  DT_DIFF="$(diff -u "$DTSI_EXPECTED" "$DTSI_ACTUAL" 2>/dev/null)"
  if [[ -z "$DT_DIFF" ]]; then
    _pass "DT-01: Patched device tree matches known-good reference"
  else
    _fail "DT-01: Patched device tree DIFFERS from reference"
    echo "         Diff (first 20 lines):"
    echo "$DT_DIFF" | head -20 | sed 's/^/         /'
    echo "         Reference: $DTSI_EXPECTED"
    echo "         Actual:    $DTSI_ACTUAL"
    echo "         If intentional, update reference: cp \"\$ACTUAL\" \"\$EXPECTED\""
  fi

  # DT-02: Verify critical properties exist in patched dtsi
  for prop in "vmmc-supply" "vqmmc-supply" "supports-sdio" "dr_mode.*peripheral"; do
    grep -q "$prop" "$DTSI_ACTUAL" 2>/dev/null \
      && _pass "DT-02: dtsi has '$prop'" \
      || _fail "DT-02: dtsi MISSING '$prop' (patch may have been silently dropped)"
  done

  # DT-03: USB host should be enabled (for RNDIS router stick support)
  for node in "u2phy1" "u2phy_host" "usb_host0_ehci" "usb_host0_ohci"; do
    if grep -A1 "^&${node}" "$DTSI_ACTUAL" 2>/dev/null | grep -q 'okay'; then
      _pass "DT-03: &${node} is enabled"
    else
      _fail "DT-03: &${node} is NOT enabled (USB host should be active for RNDIS support)"
    fi
  done
fi

# =========================================================================
# Source file consistency (checks source tree, not build output)
# These catch misconfigurations BEFORE a full build completes
# =========================================================================
echo ""
echo "--- Source file consistency ---"

# Determine source root (container: /build, host: parent of output dir).
#
# An explicit GA_SRC_ROOT wins. Without it these checks always read /build when
# it exists, which means failure injection cannot reach them: mutate.sh works on
# a COPY of the tree, the suite reads the real one, and every source mutation
# comes back "not caught" while the guard is in fact fine. A check that cannot
# be tested is a check nobody can trust.
if [[ -n "${GA_SRC_ROOT:-}" ]]; then
  SRC="$GA_SRC_ROOT"
elif [[ -d "/build/buildroot-external" ]]; then
  SRC="/build"
elif [[ -d "${OUT}/../buildroot-external" ]]; then
  SRC="$(cd "${OUT}/.." && pwd)"
else
  SRC=""
fi

# Upstream HAOS files the GA patch set changes, as the build reads them. Since
# the HAOS 18.x lift, haos/ is unmodified upstream and the GA deltas of these
# files are patches (GA layer patches-haos/); scripts/apply-haos-patches.sh
# --export writes upstream + the whole set, from a throwaway index (the haos/
# working tree is neither read nor written). Same result in the build container
# (haos/ patched) and in CI's source mode (haos/ checked out, unpatched).
HAOS_EXT_SRC=""
_RBT_REPO="${SRC:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
_RBT_HAOS_EXP="$(mktemp -d)"
if "${_RBT_REPO}/scripts/apply-haos-patches.sh" --export "$_RBT_HAOS_EXP" \
     buildroot-external/package/hassio/hassio.mk \
     buildroot-external/package/hassio/dind-import-containers.sh \
     buildroot-external/package/hassio/create-data-partition.sh \
     buildroot-external/rootfs-overlay/usr/sbin/haos-supervisor \
     buildroot-external/meta buildroot-external/scripts/rauc.sh \
     buildroot-external/genimage/partitions-os-gpt.cfg \
     buildroot-external/genimage/partitions-os-mbr.cfg \
     buildroot-external/genimage/image-raucb-nospl.cfg \
     buildroot-external/genimage/image-raucb-spl.cfg >/dev/null 2>"$_RBT_HAOS_EXP.err"; then
  HAOS_EXT_SRC="$_RBT_HAOS_EXP/buildroot-external"
  _pass "SRC-HAOS-01: upstream HAOS sources with the GA patch set exported (haos @ $(git -C "${_RBT_REPO}/haos" rev-parse --short HEAD 2>/dev/null || echo '?'))"
else
  _fail "SRC-HAOS-01: cannot export the patched HAOS sources (scripts/apply-haos-patches.sh): $(head -c 300 "$_RBT_HAOS_EXP.err")"
fi

if [[ -n "$SRC" ]]; then
  # SRC-01: hassio.mk VERSION_URL
  HASSIO_MK="${HAOS_EXT_SRC}/package/hassio/hassio.mk"
  if [[ -f "$HASSIO_MK" ]]; then
    grep -q 'greenautarky/haos-version' "$HASSIO_MK" \
      && _pass "SRC-01: hassio.mk VERSION_URL is greenautarky" \
      || _fail "SRC-01: hassio.mk VERSION_URL is NOT greenautarky"

    # SRC-02: no stale refs in hassio.mk
    if grep -qE 'oliverc7|iHost-Open-Source' "$HASSIO_MK" 2>/dev/null; then
      _fail "SRC-02: hassio.mk has stale upstream refs"
    else
      _pass "SRC-02: hassio.mk has no stale upstream refs"
    fi

    # BLD-OVERRIDE-01: hassio.mk uses ?= for HASSIO_VERSION_URL so
    # staged-rollout builds can pass an alternate URL via env-var.
    # Reverting to `=` would silently make those builds use main's
    # stable.json, baking the wrong supervisor version into the bundle
    # (caught in build #8 on 2026-05-04).
    # See ga-ihost-docs/RELEASE-STRATEGY.md and INCIDENTS/2026-05-04-*.
    if grep -qE '^HASSIO_VERSION_URL[[:space:]]+\?=' "$HASSIO_MK"; then
      _pass "BLD-OVERRIDE-01: hassio.mk HASSIO_VERSION_URL uses ?= (env-var override compatible)"
    else
      _fail "BLD-OVERRIDE-01: hassio.mk HASSIO_VERSION_URL not conditional (?=) — staged-rollout env-var override breaks"
    fi
  else
    _skip "SRC-01/02 + BLD-OVERRIDE-01" "hassio.mk not found"
  fi

  # BLD-OVERRIDE-02: ga_build.sh threads MAKE_OVERRIDES into make
  # invocations so command-line overrides actually reach the package-level
  # Makefile. Without this, env-var-only overrides get stripped by
  # Buildroot's recursive make + sub-makes (build #8 on 2026-05-04 hit
  # exactly this — env-var was set but build pulled main's stable.json).
  GA_BUILD_SH="${SRC}/scripts/ga_build.sh"
  if [[ -f "$GA_BUILD_SH" ]]; then
    if grep -q 'declare -a MAKE_OVERRIDES' "$GA_BUILD_SH" \
       && grep -q '"\${MAKE_OVERRIDES\[@\]}"' "$GA_BUILD_SH"; then
      _pass "BLD-OVERRIDE-02: ga_build.sh threads MAKE_OVERRIDES into make invocations"
    else
      _fail "BLD-OVERRIDE-02: ga_build.sh missing MAKE_OVERRIDES — staged-rollout env-var override won't propagate"
    fi
  else
    _skip "BLD-OVERRIDE-02" "ga_build.sh not found"
  fi

  # SRC-03: dind-import-containers.sh tags greenautarky
  DIND="${HAOS_EXT_SRC}/package/hassio/dind-import-containers.sh"
  if [[ -f "$DIND" ]]; then
    grep -q 'ghcr.io/greenautarky.*hassio-supervisor' "$DIND" \
      && _pass "SRC-03: dind-import tags supervisor as greenautarky" \
      || _fail "SRC-03: dind-import does NOT tag supervisor as greenautarky"

    # SRC-04: no stale refs in dind-import
    if grep -qE 'oliverc7|iHost-Open-Source' "$DIND" 2>/dev/null; then
      _fail "SRC-04: dind-import has stale upstream refs"
    else
      _pass "SRC-04: dind-import has no stale upstream refs"
    fi
  else
    _skip "SRC-03/04" "dind-import-containers.sh not found"
  fi

  # SRC-05: haos-supervisor source matches dind-import tag prefix
  HSUP_SRC="${HAOS_EXT_SRC}/rootfs-overlay/usr/sbin/haos-supervisor"
  if [[ -f "$HSUP_SRC" ]] && [[ -f "$DIND" ]]; then
    # Extract the image prefix from both files and compare
    HSUP_PREFIX="$(grep 'SUPERVISOR_IMAGE=' "$HSUP_SRC" | head -1 | sed 's/.*"\(.*\)\/.*/\1/')"
    # The 18.x launcher names the registry once (GA_SUPERVISOR_REGISTRY="...")
    # and builds the image from it: resolve one ${VAR} from its own assignment.
    if [[ "$HSUP_PREFIX" =~ ^\$\{([A-Z_]+)\}$ ]]; then
      HSUP_PREFIX="$(sed -nE "s/^${BASH_REMATCH[1]}=\"([^\"]+)\"$/\\1/p" "$HSUP_SRC" | head -1)"
    fi
    DIND_PREFIX="$(grep 'docker tag.*hassio-supervisor' "$DIND" | head -1 | sed 's/.*"\(.*\)\/.*/\1/')"
    if [[ "$HSUP_PREFIX" == "$DIND_PREFIX" ]] && [[ -n "$HSUP_PREFIX" ]]; then
      _pass "SRC-05: haos-supervisor and dind-import use same prefix: $HSUP_PREFIX"
    else
      _fail "SRC-05: prefix mismatch: haos-supervisor='$HSUP_PREFIX' vs dind-import='$DIND_PREFIX'"
    fi
  else
    _skip "SRC-05" "source files not found"
  fi

  # SRC-DIND-01: create-data-partition.sh refreshes the build dir's copy of dind-import-containers.sh before
  # running it (Odoo #2067: the ga-builder keeps ga_output between bakes; the rsynced copy of 2026-11-12
  # ran in the DSGW dev11 bake without --platform although patch 0135 was applied).
  CDP7="${HAOS_EXT_SRC}/package/hassio/create-data-partition.sh"
  if [[ -f "$CDP7" ]]; then
    grep -qE 'install .*dind-import-containers\.sh.*\$\{build_dir\}/dind-import-containers\.sh' "$CDP7" \
      && _pass "SRC-DIND-01: create-data-partition.sh installs the current dind-import-containers.sh into the build dir" \
      || _fail "SRC-DIND-01: create-data-partition.sh does NOT refresh the build dir's dind-import-containers.sh (stale incremental-workspace copy runs)"
  else
    _skip "SRC-DIND-01" "create-data-partition.sh not found"
  fi

  # SRC-06: updater.json core version is read dynamically from version.json (not hardcoded)
  # HAOS 18.x writes updater.json on the host in create-data-partition.sh (GA
  # patch 0131), not inside the dind container.
  CDP="${HAOS_EXT_SRC}/package/hassio/create-data-partition.sh"
  if [[ -f "$CDP" ]]; then
    # GA: the seed is built by the layer's gen-updater-json.sh (Odoo #2065); the
    # core version is read from version.json THERE (tests/gates/updater_seed judges the output)
    GEN_UPD="${_RBT_REPO}/buildroot-external/package/hassio/gen-updater-json.sh"
    if grep -q 'gen-updater-json\.sh' "$CDP" && grep -q 'updater\.json' "$CDP" \
       && [[ -f "$GEN_UPD" ]] && grep -q '\.core' "$GEN_UPD"; then
      _pass "SRC-06: updater.json core version is read dynamically from version.json (create-data-partition.sh)"
    elif grep 'updater.json' "$CDP" | grep -q '"latest"'; then
      _fail "SRC-06: updater.json uses 'latest' (HA rejects this)"
    else
      _fail "SRC-06: updater.json core version is not read from version.json (may be hardcoded)"
    fi
  elif [[ -f "$DIND" ]]; then
    if grep -q 'version\.json' "$DIND" && grep -q '\.core' "$DIND"; then
      _pass "SRC-06: updater.json core version is read dynamically from version.json"
    elif grep 'updater.json' "$DIND" | grep -q '"latest"'; then
      _fail "SRC-06: updater.json uses 'latest' (HA rejects this)"
    else
      _fail "SRC-06: updater.json core version is not read from version.json (may be hardcoded)"
    fi
  fi

  # SRC-07: ga_build.sh exports GA_BUILD_TIMESTAMP
  GA_BUILD="${SRC}/scripts/ga_build.sh"
  if [[ -f "$GA_BUILD" ]]; then
    grep -q 'export GA_BUILD_TIMESTAMP' "$GA_BUILD" \
      && _pass "SRC-07: ga_build.sh exports GA_BUILD_TIMESTAMP" \
      || _fail "SRC-07: ga_build.sh does NOT export GA_BUILD_TIMESTAMP"
  else
    _skip "SRC-07" "ga_build.sh not found"
  fi

  # SRC-08: post-build.sh stamps GA_BUILD_ID into os-release
  POST_BUILD="${SRC}/buildroot-external/scripts/post-build.sh"
  if [[ -f "$POST_BUILD" ]]; then
    grep -q 'GA_BUILD_ID' "$POST_BUILD" \
      && _pass "SRC-08: post-build.sh stamps GA_BUILD_ID" \
      || _fail "SRC-08: post-build.sh does NOT stamp GA_BUILD_ID"
  else
    _skip "SRC-08" "post-build.sh not found"
  fi

  # SRC-10 — REMOVED (V1.2-clean T3): SRC-10a..f checked the greenautarky/
  # frontend fork's build pipeline (greenautarky-setup.html.template,
  # entrypoint TS, bundle.cjs, entry-html.js, the Lit panel, build_frontend
  # verification). That fork is retired — the OS ships the stock
  # home-assistant-frontend inside stock Core, and the GA setup wizard now
  # lives as the greenautarky_site custom_component built in the
  # ha-greenautarky-onboarding repo. None of those source files exist in or
  # near the OS repo any more, so there is nothing here for a build-time OS
  # test to assert. The wizard build is covered by the ha-greenautarky-
  # onboarding repo's own CI; that the component reaches the device is
  # covered by BLD-FE-02 (vendored into the OS rootfs-overlay — T4).

  # SRC-11 + BLD-VER-CONSISTENCY + BLD-RELEASE-MANIFEST — REMOVED (de-fork):
  # these asserted the greenautarky/ha-core fork's build-ga-core.yml (SRC-11:
  # the Core CI wheel verifies greenautarky-setup.html; BLD-VER-CONSISTENCY:
  # HA_VERSION env == version.json.homeassistant.tinker) and the cut-release.sh
  # release manifest in greenautarky/releases (BLD-RELEASE-MANIFEST). The Core
  # fork + build-ga-core.yml are retired, and cut-release.sh /
  # bump-release-version.sh were deleted — Core ships stock
  # (ghcr.io/home-assistant/tinker-homeassistant, pinned in version.yaml
  # homeassistant_core), so there is no GA-managed Core version to cross-check
  # here. Core io.hass.version correctness is covered by VER-11; the onboarding
  # component reaching the device by BLD-FE-02.

  # SRC-12 — REMOVED (V1.2-clean T3): SRC-12a..g asserted the GA app-flow
  # redirect wired into the greenautarky/frontend fork's authorize.ts and the
  # greenautarky-setup Lit panel (ga_bypass, ga_auth_redirect, the admin
  # escape hatches). The frontend fork is retired — authorize.ts is stock
  # again and the wizard panel moved to the greenautarky_site
  # custom_component (ha-greenautarky-onboarding repo). The OS build cannot
  # assert against a fork that no longer exists; the redirect/escape-hatch
  # behaviour is now the onboarding component repo's own test surface.

  # SRC-13 — REMOVED (V1.2-clean T3): SRC-13a..c asserted that the
  # greenautarky/frontend fork's version was CI-managed (pyproject.toml
  # 0.0.0.dev0 placeholder + the GA Core fork's build-ga-core.yml injection
  # step + the Core fork's frontend pin files). With the frontend fork
  # retired and Core gone stock, there is no GA-managed frontend version:
  # stock Core pins stock home-assistant-frontend itself. Frontend version
  # correctness is now covered by VER-11 (Core io.hass.version label).

  # SRC-14 / SRC-15 / SRC-16 (frontend sources) and SRC-14d..e / BLD-ADMIN-01..04 (Core component)
  # used to read sibling checkouts of the retired frontend / Core forks, found only under
  # GA_SIBLING_REPOS -- a variable no bake or CI job ever set, so all of them were SKIP in every run
  # (a check that can never pass or fail, Odoo #1649). They now read what the bake actually ships:
  #   * the Core-component checks: the vendored greenautarky_site component in the rootfs-overlay
  #     (the same tree BLD-FE-02/03 judge; the component is synced from GHCR before the build);
  #   * the wizard-feature checks (PIN step, QR auto-PIN, Ethernet step): BLD-FE-04, on the BUILT
  #     wizard bundle inside that component. The per-source-file assertions SRC-14a..c, 15a..d and
  #     16a..c are deleted: their source files live in the frontend repo, not in the shipped
  #     artefact; the behaviour is driven end to end by tests/e2e pin-verification / ethernet-consent.
  CORE_COMP="${GA_ONBOARD_DIR:-}"

  if [[ -n "$CORE_COMP" && -d "$CORE_COMP" ]]; then
    # The component source is split into packages (onboarding/ household/ scoping/ + store.py
    # console_login.py consent_views.py), so the feature SYMBOLS are grepped over the whole tree.
    GA_COMP_DIR="$CORE_COMP"

    # SRC-14d: Core has verify_pin endpoint
    grep -rq 'verify_pin' "${GA_COMP_DIR}" --include='*.py' 2>/dev/null \
      && _pass "SRC-14d: Core has verify_pin endpoint" \
      || _fail "SRC-14d: Core missing verify_pin endpoint"

    # SRC-14e: Core has PIN rate limiting (exponential backoff)
    grep -rq 'pin_locked_until' "${GA_COMP_DIR}" --include='*.py' 2>/dev/null \
      && _pass "SRC-14e: Core has PIN rate limiting" \
      || _fail "SRC-14e: Core missing PIN rate limiting"

    # The module that defines GAAdminBypassView (it may live in any package module). Its CLASS BODY is
    # cut out (up to the next top-level definition) so the greps below judge the class and nothing
    # after it. A fixed `grep -A 30` window used to cut the class off before its redirect_uri line.
    GA_ADMIN_FILE="$(grep -rl --include='*.py' 'class GAAdminBypassView' "${GA_COMP_DIR}" 2>/dev/null | head -1)"
    GA_ADMIN_BODY=""
    [[ -n "$GA_ADMIN_FILE" ]] && GA_ADMIN_BODY="$(awk '/^class GAAdminBypassView/{f=1;print;next} f&&/^(class|def|async def|@)/{exit} f{print}' "$GA_ADMIN_FILE")"

    # BLD-ADMIN-01: Core has GAAdminBypassView (the /admin endpoint)
    [[ -n "$GA_ADMIN_FILE" ]] \
      && _pass "BLD-ADMIN-01: GAAdminBypassView class exists in core" \
      || _fail "BLD-ADMIN-01: GAAdminBypassView missing — /admin endpoint not implemented"

    # BLD-ADMIN-02: /admin URL is bound to the bypass view
    grep -qE '^\s*url\s*=\s*"/admin"' <<<"$GA_ADMIN_BODY" \
      && _pass "BLD-ADMIN-02: GAAdminBypassView is bound to /admin" \
      || _fail "BLD-ADMIN-02: GAAdminBypassView is NOT bound to /admin"

    # BLD-ADMIN-03: redirect_uri uses /config (not /lovelace) — avoids GA panel auto-default
    grep -qE 'redirect_uri.*\{origin\}/config' <<<"$GA_ADMIN_BODY" \
      && _pass "BLD-ADMIN-03: GAAdminBypassView uses /config (not /lovelace) so admin lands in HA Settings" \
      || _fail "BLD-ADMIN-03: GAAdminBypassView redirect_uri does not point to /config — admin lands back on GA panel"

    # BLD-ADMIN-04: GAAdminBypassView is registered in the component __init__.py
    # (otherwise the URL is dead). Registration stays in the component entry point.
    grep -q 'GAAdminBypassView' "${GA_COMP_DIR}/__init__.py" 2>/dev/null \
      && _pass "BLD-ADMIN-04: GAAdminBypassView is registered in greenautarky_site/__init__.py" \
      || _fail "BLD-ADMIN-04: GAAdminBypassView is NOT registered — /admin will return 404"

    # BLD-FE-04: the BUILT wizard bundle still carries the PIN step, the QR auto-PIN and the Ethernet
    # step. Element names and property names survive minification, so these are read from the
    # shipped entry bundle of EVERY flavour (frontend_latest + frontend_es5). Zero bundles is a FAIL.
    FE4_N=0; FE4_BAD=""
    while IFS= read -r _bundle; do
      FE4_N=$((FE4_N+1))
      for _tok in ga-setup-pin ga-setup-ethernet autoPin replaceState; do
        grep -q -- "$_tok" "$_bundle" 2>/dev/null || FE4_BAD="${FE4_BAD} $(basename "$_bundle"):${_tok}"
      done
    done < <(find "${GA_COMP_DIR}/frontend_bundle" -type f -name 'greenautarky-setup.*.js' 2>/dev/null | sort)
    if [[ "$FE4_N" -eq 0 ]]; then
      _fail "BLD-FE-04: no greenautarky-setup.*.js entry bundle in the vendored component — nothing was inspected"
    elif [[ -n "$FE4_BAD" ]]; then
      _fail "BLD-FE-04: wizard bundle lacks PIN/QR/Ethernet markers:${FE4_BAD}"
    else
      _pass "BLD-FE-04: ${FE4_N} wizard entry bundle(s) carry the PIN step, QR auto-PIN (autoPin, replaceState) and Ethernet step"
    fi
  else
    _skip "SRC-14d..e + BLD-ADMIN-01..04 + BLD-FE-04" "greenautarky_site not vendored in the source tree (BLD-FE-02 owns that failure)"
  fi

  # SRC-17: the RAUC keyring audit exists and is wired fail-closed.
  #
  # These are SRC-prefixed on purpose: GitHub CI only gates on FAILs matching
  # SRC-/VER-/XVER-, and the guard has to be un-removable from a PR. The audit
  # itself needs a build output and runs as RAUC-KEYRING-01 on the builder.
  # RAUC-SIG-01: the bundle must verify against the keyring THIS image ships.
  #
  # This is the check that would have caught the 2026-07-30 genimage bug on the
  # build server instead of on a device. The trust anchor and the signing key are
  # selected in two different files — install_rauc_certs() picks the keyring,
  # genimage picks the key — and nothing compared them. A mismatch produces a
  # perfectly well-formed bundle that no device carrying that keyring can
  # install, and every other check stays green: the image boots, the keyring is
  # correct, the bundle exists and is signed. It is simply signed by the wrong
  # authority.
  #
  # `rauc info --keyring=X bundle` is the exact question a device asks at install
  # time, so this asks it here, where it costs a second.
  # The bundle must be THIS build's bundle. rename_images_with_build_id() gives
  # every bundle a unique name, so images/ accumulates them across builds until
  # the periodic cleanup runs. `ls -t | head -1` would happily pick a PREVIOUS
  # build's bundle and verify it against the NEW keyring — a green result about
  # an artefact nobody is shipping. Anchor on the rootfs: the bundle wraps it,
  # so a bundle older than the rootfs cannot be the one this build produced.
  _rauc_bin="$(find "${OUT}/host" -name rauc -type f -perm -u+x 2>/dev/null | head -1)"
  _bundle="$(ls -t "${OUT}"/images/*.raucb 2>/dev/null | head -1)"
  _kr="${TARGET}/etc/rauc/keyring.pem"
  _rootfs="${OUT}/images/rootfs.erofs"
  if [[ -n "$_bundle" && -f "$_rootfs" && ! "$_bundle" -nt "$_rootfs" ]]; then
    _fail "RAUC-SIG-01: the newest bundle ($(basename "$_bundle")) is OLDER than rootfs.erofs — it is left over from an earlier build. This run produced no bundle to verify."
  elif [[ -n "$_rauc_bin" && -n "$_bundle" && -f "$_kr" ]]; then
    if _sig_out="$("$_rauc_bin" info --keyring="$_kr" "$_bundle" 2>&1)"; then
      _signer="$(printf '%s' "$_sig_out" | sed -n "s/.*Verified inline signature by '\([^']*\)'.*/\1/p" | head -1)"
      # Deciding purely on exit status makes this a negative assertion: if the
      # output format ever changes, the parse yields nothing and the check still
      # passes, reporting "signer: unnamed". Requiring a named signer turns it
      # into a positive one — we assert what verified, not merely that nothing
      # went wrong.
      if [[ -n "$_signer" ]]; then
        _pass "RAUC-SIG-01: the bundle verifies against the shipped keyring (signer: ${_signer})"
      else
        _fail "RAUC-SIG-01: rauc info exited 0 but named no signer — the output could not be parsed, so this is NOT evidence the bundle verified. Check the rauc version's output format."
        printf '%s\n' "$_sig_out" | head -4 | sed 's/^/        /'
      fi
    else
      _fail "RAUC-SIG-01: the bundle does NOT verify against the keyring this image ships — a device with this keyring would REJECT this update. Signing key and trust anchor disagree."
      printf '%s\n' "$_sig_out" | head -4 | sed 's/^/        /'
    fi
  elif [[ -f "$_rootfs" ]]; then
    # On a build output a skip is not an acceptable outcome (one build mode,
    # ADR-0027 D9 — every build is a release candidate). The one check standing
    # between a mis-signed bundle and a fleet that cannot install it must not
    # be allowed to quietly not run.
    _fail "RAUC-SIG-01: could not run on a build output (rauc binary, bundle or keyring missing) — an image may not ship without this evidence."
  else
    _skip "RAUC-SIG-01: bundle verifies against its own keyring" "no rauc binary, bundle or keyring in this run"
  fi

  # SRC-22: the bundle signing key must not be hardcoded in the genimage config.
  #
  # The RAUC bundle is signed by genimage, not by rauc.sh, and until 2026-07-30
  # both raucb configs carried a literal `key = "/build/key.pem"`. So every dev
  # build signed with the PRODUCTION key regardless of what the rest of the
  # build believed it was doing — and after the dev/prod trust split it would
  # have produced a bundle that cannot verify against its own keyring, with the
  # failure appearing only at install time on a device.
  #
  # Checkable without a build, which is the point: a literal here is invisible
  # in a green build and only shows up on hardware.
  # The configs are upstream files since HAOS 18.x (the GA signing delta is a
  # patch), so they are read as the build sees them: the exported, patched copy.
  # A loop over a glob that matches nothing passes -- after the lift it matched
  # nothing for a while, unnoticed -- so the number inspected is asserted.
  _gi_bad=""; _gi_n=0
  for _cfg in "${HAOS_EXT_SRC:-/nonexistent}"/genimage/image-raucb-*.cfg; do
    [[ -f "$_cfg" ]] || continue
    _gi_n=$((_gi_n+1))
    if grep -qE '^[[:space:]]*(key|cert)[[:space:]]*=[[:space:]]*"/' "$_cfg"; then
      _gi_bad+="$(basename "$_cfg") "
    fi
  done
  if (( _gi_n < 2 )); then
    _fail "SRC-22: inspected ${_gi_n} raucb genimage config(s), expected 2 (nospl + spl) -- a check over nothing is not a pass"
  elif [[ -z "$_gi_bad" ]]; then
    _pass "SRC-22: ${_gi_n} raucb genimage configs take the signing material from the build mode, not a literal path"
  else
    _fail "SRC-22: hardcoded signing key/cert path in: ${_gi_bad}— a dev build would sign with production material"
  fi

  # SRC-20: the Supervisor must be able to SEE /etc/ga-services.conf.
  #
  # Its DNS plugin reads that file to learn which host serves GA services and
  # injects influx/loki/ota.greenautarky.com into CoreDNS for containers and
  # add-ons. The file was never mounted, so the read failed inside the container
  # and the plugin fell back to a HARDCODED address (dns.py:429) that had been
  # superseded four weeks earlier and whose certificate had expired — every
  # add-on doing HTTPS to a GA name got a TLS failure, and the only trace was
  # one INFO line.
  #
  # The mount is one line in haos-supervisor and easy to lose in a rebase, so
  # it gets a guard. SRC- prefix: GitHub CI gates on these, so it cannot be
  # dropped from a PR.
  _SUP_LAUNCH="${TARGET}/usr/sbin/haos-supervisor"
  if [[ -f "$_SUP_LAUNCH" ]]; then
    if grep -q 'GA_SERVICES_MOUNT' "$_SUP_LAUNCH" && \
       grep -q '/etc/ga-services.conf:/etc/ga-services.conf:ro' "$_SUP_LAUNCH"; then
      _pass "SRC-20: Supervisor container gets /etc/ga-services.conf mounted (read-only)"
    else
      _fail "SRC-20: haos-supervisor does NOT mount /etc/ga-services.conf — the DNS plugin will silently use its hardcoded fallback IP"
    fi
  else
    _missing_in_image "SRC-20" "${_SUP_LAUNCH} missing -- the Supervisor launcher is not in the image"
  fi

  # SRC-19: nothing may be written into target/ after the rootfs is sealed.
  #
  # buildroot seals rootfs.erofs, and anything written into $OUT/target after
  # that is DEAD: it never reaches the device, while the code that wrote it looks
  # like it worked. /etc/ga-build-id is the counter-example that proves the
  # mechanism — written 98 seconds EARLIER, and it IS on the device.
  #
  # This guard shipped this morning with six known-dead files allowlisted, on the
  # reasoning that "the intent is probably right and the placement wrong". That
  # reasoning was wrong, and the allowlist is now EMPTY because the six copies are
  # deleted rather than repaired:
  #
  #   the two SBOMs and the four ga-build files all already have a primary home in
  #   $OUT/images (images/sbom-*.json, images/configs/) — the artifact directory
  #   that IS the builder-side deliverable. The target/ copies were second copies,
  #   and shipping them would have put a component-and-version inventory on a
  #   read-only 300 MB partition in a customer's home to answer a question
  #   /etc/ga-build-id and GA_RELEASE already answer.
  #
  # So the guard is unconditional now: a post-seal write into target/ is a defect,
  # with no exceptions to remember.
  if [[ -f "${OUT}/images/rootfs.erofs" && -d "${TARGET}" ]]; then
    _dead=""
    while IFS= read -r _f; do
      [[ -n "$_f" ]] && _dead+="${_f#"${TARGET}"} "
    done < <(find "${TARGET}" -newer "${OUT}/images/rootfs.erofs" -type f 2>/dev/null)
    if [[ -z "$_dead" ]]; then
      _pass "SRC-19: nothing written into target/ after the rootfs was sealed"
    else
      _fail "SRC-19: file(s) written into target/ AFTER rootfs.erofs was sealed — they will NOT reach the device: ${_dead}"
    fi
  else
    _skip "SRC-19: post-seal target writes" "no rootfs.erofs or target tree in this run"
  fi

  # SRC-18: no PRIVATE key may ship in the rootfs.
  #
  # This suite audits the keyring's public anchors in detail and says nothing
  # about the opposite direction. The asymmetry matters because the two failures
  # are not equally recoverable: a wrong trust anchor blocks OTA and is annoying;
  # a LEAKED signing key means every device accepts attacker-built bundles
  # forever, and the keyring ships read-only in the rootfs, so it cannot be
  # rotated without touching each device physically. There is no remote recovery
  # from that, which is exactly why it deserves a build-time check rather than a
  # review habit.
  #
  # Nothing in the build is supposed to copy key.pem into the target — but "not
  # supposed to" is what a rootfs-overlay addition, a stray cp in a hook, or a
  # future package can quietly change. The check is cheap; the failure is not.
  #
  # SRC- prefix so GitHub CI gates on it and it cannot be dropped from a PR.
  if [[ -d "${TARGET}" ]]; then
    _leaked=""
    while IFS= read -r _f; do
      grep -qE -- "-----BEGIN (RSA |EC |OPENSSH )?PRIVATE KEY-----" "$_f" 2>/dev/null \
        && _leaked+="${_f#"${TARGET}"} "
    done < <(find "${TARGET}" -type f \( -name "*.pem" -o -name "*.key" -o -name "*.p12" \
               -o -name "*.pfx" -o -name "id_rsa" -o -name "id_ecdsa" -o -name "id_ed25519" \) 2>/dev/null)
    if [[ -z "$_leaked" ]]; then
      _pass "SRC-18: no private key in the shipped rootfs"
    else
      _fail "SRC-18: PRIVATE KEY(S) IN THE SHIPPED ROOTFS: ${_leaked}— a leaked OTA signing key cannot be rotated remotely (read-only keyring); treat as an incident, not a build failure"
    fi
  else
    _skip "SRC-18: private-key leak scan" "no target tree in this run"
  fi

  KR_AUDIT="${SRC}/scripts/verify-rauc-keyring.sh"
  if [[ -f "$KR_AUDIT" ]]; then
    [[ -x "$KR_AUDIT" ]] \
      && _pass "SRC-17a: verify-rauc-keyring.sh exists and is executable" \
      || _fail "SRC-17a: verify-rauc-keyring.sh is not executable (ga_build.sh would skip it)"

    bash -n "$KR_AUDIT" 2>/dev/null \
      && _pass "SRC-17b: verify-rauc-keyring.sh parses (bash -n)" \
      || _fail "SRC-17b: verify-rauc-keyring.sh has a syntax error (bash -n)"

  else
    _fail "SRC-17a..b: scripts/verify-rauc-keyring.sh is MISSING — the shipped trust set would go unverified"
  fi

  # SRC-17d: ga_build.sh must invoke it AND abort on prod. A build that logs the
  # audit but ships anyway is the same failure mode as the CVE scan that printed
  # "complete" while covering 0 of 208 packages (#249).
  if [[ -f "${SRC}/scripts/ga_build.sh" ]]; then
    if grep -q 'verify-rauc-keyring.sh' "${SRC}/scripts/ga_build.sh" \
       && grep -qE '_kr_rc' "${SRC}/scripts/ga_build.sh"; then
      _pass "SRC-17d: ga_build.sh runs the keyring audit and inspects its exit code"
    else
      _fail "SRC-17d: ga_build.sh does not run the keyring audit fail-closed (missing call or unchecked exit code)"
    fi
  else
    _skip "SRC-17d: ga_build.sh wiring" "ga_build.sh not found"
  fi

  # SRC-09: Global stale reference scan across all functional source
  STALE_COUNT=0
  for dir in "${SRC}/buildroot-external/package" "${SRC}/buildroot-external/rootfs-overlay" "${SRC}/scripts"; do
    [[ -d "$dir" ]] || continue
    hits=$(grep -rlE 'oliverc7|iHost-Open-Source-Project' "$dir" 2>/dev/null | wc -l)
    STALE_COUNT=$((STALE_COUNT + hits))
  done
  if [[ "$STALE_COUNT" -eq 0 ]]; then
    _pass "SRC-09: No stale refs (oliverc7/iHost-Open-Source) in functional source"
  else
    _fail "SRC-09: Found $STALE_COUNT file(s) with stale upstream refs in functional source"
  fi

  # =========================================================================
  # GAOS — V1.2-clean OS bake (replaces the retired fork model)
  # Asserts the V1.2-clean OS bakes the GA addon container images into the
  # local Docker store (addon-images.json) and that ga-bootstrap.service
  # registers the public greenautarky/vibe_addons addon repository and
  # installs the ga_manager addon FROM it (a repo-linked addon, NOT a
  # `local_*` addon — so a self-provisioned device's install path is
  # identical to a normal "add the repo, install the addon" flow).
  # See ga-ihost-docs/V1.2-CLEAN-REBUILD.md T4. These check the source
  # overlay tree, so they run without a full build.
  # =========================================================================
  echo ""
  echo "--- GAOS: V1.2-clean OS bake (vibe_addons repo + image bake + bootstrap) ---"

  ADDON_IMAGES_JSON="${SRC}/buildroot-external/package/hassio/addon-images.json"
  # ga-bootstrap migrated to a Tier-2 OCI component (PR #33). sync-components.sh
  # extracts the script into usr/sbin/ and the systemd unit into etc/systemd/system/.
  # ga-bootstrap-disk is NOT a Tier-2 component (pre-Supervisor, bound to the OS
  # image lifecycle) — it stays at the rootfs-baked path under usr/lib/systemd/system/.
  GA_BOOTSTRAP="${SRC}/buildroot-external/rootfs-overlay/usr/sbin/ga-bootstrap"
  OVL_USRLIB_SYSTEMD="${SRC}/buildroot-external/rootfs-overlay/usr/lib/systemd/system"
  OVL_ETC_SYSTEMD="${SRC}/buildroot-external/rootfs-overlay/etc/systemd/system"
  # Resolve which dir holds each unit — ga-bootstrap (Tier-2) lives in etc/,
  # ga-bootstrap-disk (rootfs-baked) lives in usr/lib/. A single helper that
  # finds either keeps the test future-proof if a unit moves later.
  _find_unit() {
    local svc="$1"
    if [[ -f "${OVL_ETC_SYSTEMD}/${svc}" ]]; then
      printf '%s' "${OVL_ETC_SYSTEMD}/${svc}"
    elif [[ -f "${OVL_USRLIB_SYSTEMD}/${svc}" ]]; then
      printf '%s' "${OVL_USRLIB_SYSTEMD}/${svc}"
    fi
  }

  # GAOS-01: addon-images.json includes a ga_manager entry (so the addon
  # container image is baked into the data partition's docker store and the
  # repo-linked addon installs offline on first boot).
  if [[ -f "$ADDON_IMAGES_JSON" ]]; then
    GAOS_MGR_IMG="$(jq -r '.addons.ga_manager.image // empty' "$ADDON_IMAGES_JSON" 2>/dev/null)"
    if [[ -n "$GAOS_MGR_IMG" ]]; then
      _pass "GAOS-01: addon-images.json has a ga_manager entry ($GAOS_MGR_IMG)"
    else
      _fail "GAOS-01: addon-images.json has NO ga_manager entry — addon won't be baked offline"
    fi
  else
    _skip "GAOS-01" "addon-images.json not found at $ADDON_IMAGES_JSON"
  fi

  # GAOS-02: ga-bootstrap registers the public vibe_addons addon repository
  # (a repo-linked addon flow — NOT obsolete `local_*` addons). The vendored
  # local-addons overlay tree must be GONE.
  if [[ -f "$GA_BOOTSTRAP" ]]; then
    grep -qE 'github\.com/greenautarky/vibe_addons' "$GA_BOOTSTRAP" 2>/dev/null \
      && _pass "GAOS-02: ga-bootstrap registers the greenautarky/vibe_addons addon repo" \
      || _fail "GAOS-02: ga-bootstrap does NOT reference the vibe_addons addon repo"
    grep -qE '\bha\b.*store add|store add' "$GA_BOOTSTRAP" 2>/dev/null \
      && _pass "GAOS-02b: ga-bootstrap uses 'ha store add' to register the repo" \
      || _fail "GAOS-02b: ga-bootstrap does NOT 'ha store add' the repo"
  else
    _fail "GAOS-02: ga-bootstrap script missing ($GA_BOOTSTRAP)"
  fi
  if [[ -d "${SRC}/buildroot-external/rootfs-overlay/usr/share/ga/local-addons" ]]; then
    _fail "GAOS-02c: obsolete vendored local-addons overlay tree still present — must be removed"
  else
    _pass "GAOS-02c: obsolete vendored local-addons overlay tree removed"
  fi

  # GAOS-03: ga-bootstrap resolves the repo-prefixed addon slug DYNAMICALLY
  # (the Supervisor assigns a git-repo addon `<repo_id>_ga_manager`, a hash
  # prefix — never `local_`). The script must NOT hardcode a `local_ga_manager`
  # install slug.
  if [[ -f "$GA_BOOTSTRAP" ]]; then
    # Ignore comment lines — a header comment may mention `local_ga_manager`
    # to explain the contrast; what matters is no code hardcodes it.
    if grep -vE '^[[:space:]]*#' "$GA_BOOTSTRAP" 2>/dev/null \
        | grep -qE 'local_ga_manager'; then
      _fail "GAOS-03: ga-bootstrap still hardcodes a 'local_ga_manager' slug in code — must resolve dynamically"
    else
      _pass "GAOS-03: ga-bootstrap does not hardcode a 'local_ga_manager' slug in code"
    fi
    # Either the slug is resolved dynamically (= old rootfs ga-bootstrap
    # pattern: `resolve_ga_manager_slug` / `ha store addons` lookup) OR
    # it's a pinned constant + env-overridable (= Tier-2 v1.1.0+ pattern:
    # `GA_MANAGER_SLUG="${GA_MANAGER_SLUG:-99f1cad4_ga_manager}"`).
    # Both are valid — the constant works because vibe_addons' repo-id
    # hash is fleet-stable (= `99f1cad4_`) and the env override makes
    # field-overrides + tests trivial. Failing means we have NEITHER
    # discipline, i.e. a real `local_*` or unresolved slug.
    if grep -qE 'resolve_ga_manager_slug|store addons' "$GA_BOOTSTRAP" 2>/dev/null; then
      _pass "GAOS-03b: ga-bootstrap resolves the repo-prefixed slug from the store listing"
    elif grep -qE '^\s*GA_MANAGER_SLUG="\$\{GA_MANAGER_SLUG:-[a-f0-9]+_[a-z_]+\}"' "$GA_BOOTSTRAP" 2>/dev/null; then
      _pass "GAOS-03b: ga-bootstrap uses a pinned-constant slug with env override (Tier-2 pattern)"
    else
      _fail "GAOS-03b: ga-bootstrap does NOT resolve the slug dynamically AND has no pinned-constant pattern — verify the install path"
    fi
  else
    _skip "GAOS-03" "ga-bootstrap script not found"
  fi

  # GAOS-04: every addon image baked into addon-images.json carries a real
  # image ref (no empty/`latest` tag); the ga_manager image is on the
  # greenautarky GHCR namespace — matching the vibe_addons config.yaml.
  if [[ -f "$ADDON_IMAGES_JSON" ]]; then
    GAOS_BAD=0
    while IFS= read -r _img; do
      [[ -z "$_img" || "$_img" == "null" ]] && GAOS_BAD=$((GAOS_BAD + 1))
      [[ "$_img" == *":latest" ]] && GAOS_BAD=$((GAOS_BAD + 1))
    done < <(jq -r '.addons | to_entries[] | .value.image' "$ADDON_IMAGES_JSON" 2>/dev/null)
    if [[ "$GAOS_BAD" -eq 0 ]]; then
      _pass "GAOS-04: all addon-images.json image refs are concrete (no empty/:latest)"
    else
      _fail "GAOS-04: addon-images.json has $GAOS_BAD bad image ref(s) (empty or :latest)"
    fi
    GAOS_MGR_IMG="$(jq -r '.addons.ga_manager.image // empty' "$ADDON_IMAGES_JSON" 2>/dev/null)"
    if [[ "$GAOS_MGR_IMG" == ghcr.io/greenautarky/ga_manager-* ]]; then
      _pass "GAOS-04b: ga_manager baked image matches the vibe_addons config.yaml image: ($GAOS_MGR_IMG)"
    else
      _fail "GAOS-04b: ga_manager baked image ($GAOS_MGR_IMG) != ghcr.io/greenautarky/ga_manager-{arch}"
    fi
  else
    _skip "GAOS-04" "addon-images.json not found"
  fi

  # GAOS-05: ga-bootstrap.service + ga-bootstrap-disk.service exist in the
  # overlay. ga-bootstrap registers the vibe_addons repo and installs/runs
  # the ga_manager addon from it every boot; ga-bootstrap-disk does the
  # early eMMC erase + OS marker.
  for _svc in ga-bootstrap.service ga-bootstrap-disk.service; do
    _svc_path="$(_find_unit "${_svc}")"
    [[ -n "${_svc_path}" ]] \
      && _pass "GAOS-05: ${_svc} unit present in overlay (${_svc_path#${SRC}/})" \
      || _fail "GAOS-05: ${_svc} NOT present in overlay (neither ${OVL_ETC_SYSTEMD} nor ${OVL_USRLIB_SYSTEMD})"
  done

  # GAOS-06: both bootstrap services are ENABLED via .wants/ symlinks.
  # ga-bootstrap → multi-user.target.wants, ga-bootstrap-disk → sysinit.
  if [[ -L "${OVL_ETC_SYSTEMD}/multi-user.target.wants/ga-bootstrap.service" ]]; then
    _pass "GAOS-06: ga-bootstrap.service enabled (multi-user.target.wants symlink)"
  else
    _fail "GAOS-06: ga-bootstrap.service NOT enabled — no multi-user.target.wants symlink"
  fi
  if [[ -L "${OVL_ETC_SYSTEMD}/sysinit.target.wants/ga-bootstrap-disk.service" ]]; then
    _pass "GAOS-06: ga-bootstrap-disk.service enabled (sysinit.target.wants symlink)"
  else
    _fail "GAOS-06: ga-bootstrap-disk.service NOT enabled — no sysinit.target.wants symlink"
  fi

  # GAOS-07: ga-bootstrap.service is ordered after the Supervisor — it
  # registers the vibe_addons repo and installs the ga_manager addon
  # through the Supervisor API. The unit name is `hassio-supervisor`
  # (the HAOS convention), not `hassos-supervisor`. Accept both spellings
  # for backward-compat with the old rootfs-baked unit, which used the
  # `hassos-` typo in some checkouts.
  _bootstrap_svc_path="$(_find_unit ga-bootstrap.service)"
  if [[ -n "${_bootstrap_svc_path}" ]]; then
    grep -qE '(After|Requires)=.*(hassio|hassos|haos)-supervisor' "${_bootstrap_svc_path}" 2>/dev/null \
      && _pass "GAOS-07: ga-bootstrap.service ordered after hassio-supervisor (${_bootstrap_svc_path#${SRC}/})" \
      || _fail "GAOS-07: ga-bootstrap.service NOT ordered after hassio-supervisor — addon install will race the Supervisor"
  else
    _skip "GAOS-07" "ga-bootstrap.service not found in overlay"
  fi

  # BLD-SUP-DNS: the Supervisor the image BAKES has the GA DNS entries in dns.py.
  # Read from the baked Supervisor image archive (the file the device runs), not from a sibling
  # checkout of the fork: that lookup (GA_SIBLING_REPOS) was never set by any bake or CI job, so
  # these checks, SVC-09* and INT-05 were SKIP in every run (Odoo #1649). Present only after a full
  # build (the image archives are pulled by the bake); an archive that is there but yields no
  # dns.py is a FAIL, not a skip.
  SUP_ARCHIVE="$(ls "${OUT}/build/hassio-1.0.0/images/"*hassio-supervisor*.tar 2>/dev/null | head -n 1 || true)"
  DNS_SRC=""; DNS_RC=1
  if [[ -n "$SUP_ARCHIVE" ]]; then
    DNS_SRC="$(python3 "${SRC}/scripts/archive-extract-file.py" "$SUP_ARCHIVE" usr/src/supervisor/supervisor/plugins/dns.py 2>/dev/null)"; DNS_RC=$?
  fi
  _dns_has() { grep -qF -- "$1" <<<"$DNS_SRC"; }
  if [[ -n "$SUP_ARCHIVE" ]]; then
    if [[ "$DNS_RC" -eq 0 && -n "$DNS_SRC" ]]; then
      _dns_has 'ota.greenautarky.com' \
        && _pass "BLD-SUP-DNS-a: dns.py has ota.greenautarky.com" \
        || _fail "BLD-SUP-DNS-a: dns.py missing ota.greenautarky.com — Supervisor won't inject GA DNS"

      _dns_has 'influx.greenautarky.com' \
        && _pass "BLD-SUP-DNS-b: dns.py has influx.greenautarky.com" \
        || _fail "BLD-SUP-DNS-b: dns.py missing influx.greenautarky.com"

      _dns_has 'loki.greenautarky.com' \
        && _pass "BLD-SUP-DNS-c: dns.py has loki.greenautarky.com" \
        || _fail "BLD-SUP-DNS-c: dns.py missing loki.greenautarky.com"

      # SVC-09: Supervisor dns.py reads ga-services.conf (not hardcoded IP)
      _dns_has '_load_ga_services_ip' \
        && _pass "SVC-09: dns.py uses _load_ga_services_ip (centralized config)" \
        || _fail "SVC-09: dns.py does NOT use _load_ga_services_ip — IP may be hardcoded"

      # SVC-09b: Supervisor dns.py uses dynamic OTA picker (consistent with host)
      _dns_has '_load_ga_ota_ip' \
        && _pass "SVC-09b: dns.py uses _load_ga_ota_ip (dynamic ota failover)" \
        || _fail "SVC-09b: dns.py does NOT use _load_ga_ota_ip — ota may diverge from host /etc/hosts"

      # SVC-09c: Supervisor dns.py hardcoded fallback matches current GA_SERVICES_IP
      EXPECTED_IP=$(grep '^GA_SERVICES_IP=' "${SRC}/buildroot-external/rootfs-overlay/etc/ga-services.conf" 2>/dev/null | cut -d= -f2 | tr -d '"' | tr -d "'" | tr -d ' ')
      if [ -n "$EXPECTED_IP" ]; then
        if _dns_has "_GA_HARDCODED_FALLBACK_IP = \"$EXPECTED_IP\""; then
          _pass "SVC-09c: dns.py hardcoded fallback ($EXPECTED_IP) matches ga-services.conf"
        else
          _fail "SVC-09c: dns.py hardcoded fallback does NOT match ga-services.conf ($EXPECTED_IP)"
        fi
      else
        _skip "SVC-09c" "could not parse GA_SERVICES_IP from ga-services.conf"
      fi
    else
      _fail "BLD-SUP-DNS-a..c: usr/src/supervisor/supervisor/plugins/dns.py could not be read from $(basename "$SUP_ARCHIVE") (rc=${DNS_RC}) — nothing was inspected"
    fi
  else
    _skip "BLD-SUP-DNS-a..c + SVC-09/09b/09c" "no Supervisor image archive in the build output (only present after full build)"
  fi

  # =========================================================================
  # Integration: ga-services.conf ↔ service configs ↔ dns.py consistency
  # =========================================================================
  echo ""
  echo "--- Integration: endpoint hostname consistency ---"

  SVC_CONF="${SRC}/buildroot-external/rootfs-overlay/etc/ga-services.conf"
  TEL_CONF="${SRC}/buildroot-external/package/telegraf/telegraf.conf"
  TEL_DEBUG="${SRC}/buildroot-external/package/telegraf/telegraf-debug.conf"
  FB_CONF="${SRC}/buildroot-external/package/fluent-bit-config/fluent-bit.conf"
  FB_DEBUG="${SRC}/buildroot-external/package/fluent-bit-config/fluent-bit-debug.conf"

  if [[ -f "$SVC_CONF" ]]; then
    # Load hostnames from ga-services.conf
    _INFLUX_HOST=$(grep 'GA_INFLUX_HOST=' "$SVC_CONF" | head -1 | cut -d= -f2)
    _LOKI_HOST=$(grep 'GA_LOKI_HOST=' "$SVC_CONF" | head -1 | cut -d= -f2)
    _OTA_HOST=$(grep 'GA_OTA_HOST=' "$SVC_CONF" | head -1 | cut -d= -f2)

    # INT-01: telegraf.conf uses the same influx hostname as ga-services.conf
    if [[ -f "$TEL_CONF" ]] && grep -q "$_INFLUX_HOST" "$TEL_CONF" 2>/dev/null; then
      _pass "INT-01: telegraf.conf influx host matches ga-services.conf ($_INFLUX_HOST)"
    else
      _fail "INT-01: telegraf.conf influx host does NOT match ga-services.conf ($_INFLUX_HOST)"
    fi

    # INT-02: telegraf-debug.conf uses the same influx hostname
    if [[ -f "$TEL_DEBUG" ]] && grep -q "$_INFLUX_HOST" "$TEL_DEBUG" 2>/dev/null; then
      _pass "INT-02: telegraf-debug.conf influx host matches ga-services.conf"
    elif [[ ! -f "$TEL_DEBUG" ]]; then
      _skip "INT-02" "telegraf-debug.conf not found"
    else
      _fail "INT-02: telegraf-debug.conf influx host mismatch"
    fi

    # INT-03: fluent-bit.conf points at Loki correctly. Since #172 the OUTPUT
    # Host is env-based (`Host ${LOKI_HOST}`; without a per-device credential the unit does not start,
    # see fluent_bit_no_anonymous), so accept EITHER the ${LOKI_HOST} indirection OR
    # the literal host from ga-services.conf — both are correct.
    if [[ -f "$FB_CONF" ]] && grep -qE "\\$\\{LOKI_HOST\\}|$_LOKI_HOST" "$FB_CONF" 2>/dev/null; then
      _pass "INT-03: fluent-bit.conf loki output configured (env \${LOKI_HOST} or $_LOKI_HOST)"
    else
      _fail "INT-03: fluent-bit.conf has no loki host (neither \${LOKI_HOST} nor $_LOKI_HOST)"
    fi

    # INT-04: fluent-bit-debug.conf, same env-or-literal check (see INT-03).
    # #172 moved its OUTPUT Host to ${LOKI_HOST} too — the old literal grep
    # false-failed on a config that is in fact correct.
    if [[ ! -f "$FB_DEBUG" ]]; then
      _skip "INT-04" "fluent-bit-debug.conf not found"
    elif grep -qE "\\$\\{LOKI_HOST\\}|$_LOKI_HOST" "$FB_DEBUG" 2>/dev/null; then
      _pass "INT-04: fluent-bit-debug.conf loki output configured (env \${LOKI_HOST} or $_LOKI_HOST)"
    else
      _fail "INT-04: fluent-bit-debug.conf has no loki host (neither \${LOKI_HOST} nor $_LOKI_HOST)"
    fi

    # INT-05: Supervisor dns.py has all three hostnames from ga-services.conf
    if [[ "$DNS_RC" -eq 0 && -n "$DNS_SRC" ]]; then
      _dns_ok=true
      for _host in "$_INFLUX_HOST" "$_LOKI_HOST" "$_OTA_HOST"; do
        _dns_has "$_host" || _dns_ok=false
      done
      if $_dns_ok; then
        _pass "INT-05: dns.py has all 3 hostnames from ga-services.conf"
      else
        _fail "INT-05: dns.py missing hostnames from ga-services.conf — containers won't resolve GA services"
      fi
    else
      _skip "INT-05" "no readable Supervisor dns.py (BLD-SUP-DNS owns that failure; image archive only after full build)"
    fi

    # INT-06: ga-update-hosts script references all hostnames from ga-services.conf
    _UH="${SRC}/buildroot-external/rootfs-overlay/usr/sbin/ga-update-hosts"
    if [[ -f "$_UH" ]]; then
      _uh_ok=true
      for _var in "GA_INFLUX_HOST" "GA_LOKI_HOST" "GA_OTA_HOST"; do
        grep -q "$_var" "$_UH" 2>/dev/null || _uh_ok=false
      done
      if $_uh_ok; then
        _pass "INT-06: ga-update-hosts uses all hostname vars from ga-services.conf"
      else
        _fail "INT-06: ga-update-hosts missing hostname vars — /etc/hosts will be incomplete"
      fi
    else
      _skip "INT-06" "ga-update-hosts not found"
    fi

    # INT-07: No hardcoded ga-tools IP in telegraf/fluent-bit configs
    _SVC_IP=$(grep 'GA_SERVICES_IP=' "$SVC_CONF" | head -1 | cut -d= -f2)
    _hardcoded=false
    for _cfg in "$TEL_CONF" "$TEL_DEBUG" "$FB_CONF" "$FB_DEBUG"; do
      [[ -f "$_cfg" ]] && grep -qE "^[^#]*$_SVC_IP" "$_cfg" 2>/dev/null && _hardcoded=true
    done
    if ! $_hardcoded; then
      _pass "INT-07: No hardcoded ga-tools IP in service configs (using hostnames)"
    else
      _fail "INT-07: Found hardcoded IP $_SVC_IP in service config — should use hostname"
    fi

    # INT-08: ga-services.conf IP is valid IPv4
    if echo "$_SVC_IP" | grep -qE '^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$'; then
      _pass "INT-08: GA_SERVICES_IP is valid IPv4 ($_SVC_IP)"
    else
      _fail "INT-08: GA_SERVICES_IP is NOT valid IPv4 ($_SVC_IP)"
    fi

  else
    _skip "INT-01..08" "ga-services.conf not found at $SVC_CONF"
  fi

  # =========================================================================
  # Cross-repo version alignment (fetches stable.json, compares with local)
  # =========================================================================
  echo ""
  echo "--- Cross-repo version alignment ---"

  # DERIVE the URL from hassio.mk instead of repeating it.
  #
  # This block used to hardcode the release/v1.2-rebuild branch, with a comment
  # saying "this is the SAME branch the OS build itself reads — see hassio.mk
  # HASSIO_VERSION_URL". True when written. Then #295 moved hassio.mk to main/
  # (the old branch had been dead since 2026-06-01 and was serving supervisor
  # 2025.11.4.5 against a version.yaml pin of 2025.11.4.6 — the first-boot store
  # lock) and this copy was not moved with it.
  #
  # The result was XVER-07 failing with
  #   "build version.json supervisor (2025.11.4.6) != stable.json (2025.11.4.5)"
  # which read exactly like a broken version chain and was in fact the test
  # comparing the new build against the dead branch. A false alarm that looks
  # identical to the real thing is worse than no test: the next person spends
  # the afternoon on the fleet-wide channel file instead of the two lines that
  # actually disagree.
  #
  # So the coupling is now mechanical. Two places that MUST agree should not be
  # two places. If the URL cannot be read from hassio.mk this FAILS rather than
  # falling back to a guess — a guess is what created this.
  _HASSIO_MK="${HAOS_EXT_SRC}/package/hassio/hassio.mk"
  _VER_BASE="$(sed -n 's/^HASSIO_VERSION_URL[[:space:]]*?\?=[[:space:]]*"\([^"]*\)".*/\1/p' "$_HASSIO_MK" 2>/dev/null | head -1)"
  # The board's channel directory below that URL (Odoo #2176 B1b): the DSGW-210 on channel stable
  # reads and polls line/1.6/dsgw210/. Asked of the ONE rule (board-channel-dir.sh, called by patch
  # 0138 in hassio.mk). A tree without the rule has no directory; a rule that refuses = XVER-00 FAIL.
  _rbt_chdir=""
  _rbt_chan_for_dir="stable"
  grep -q "^BR2_PACKAGE_HASSIO_CHANNEL_BETA=y" "$_RBT_DEFCONFIG" 2>/dev/null && _rbt_chan_for_dir="beta"
  grep -q "^BR2_PACKAGE_HASSIO_CHANNEL_DEV=y" "$_RBT_DEFCONFIG" 2>/dev/null && _rbt_chan_for_dir="dev"
  _rbt_bcd="${_RBT_ROOT:-${SRC:-.}}/${GA_LAYER_DIR:-buildroot-external}/package/hassio/board-channel-dir.sh"
  if [[ "$_RBT_BOARD" != ihost && -n "$_VER_BASE" && ! -f "$_rbt_bcd" ]]; then
    _fail "XVER-00: board ${_RBT_BOARD} needs ${_rbt_bcd} (the board's channel directory) and it is missing"
    _VER_BASE=""
  elif [[ -f "$_rbt_bcd" && -n "$_VER_BASE" ]]; then
    if _rbt_chdir="$(sh "$_rbt_bcd" "$_RBT_BOARD" "$_rbt_chan_for_dir" 2>&1)"; then
      [[ "$_rbt_chdir" == none ]] && _rbt_chdir=""
      _VER_BASE="${_VER_BASE}${_rbt_chdir}"
    else
      _fail "XVER-00: board-channel-dir.sh refuses board ${_RBT_BOARD} channel ${_rbt_chan_for_dir}: ${_rbt_chdir}"
      _rbt_chdir=""; _VER_BASE=""
    fi
  fi
  if [[ -z "$_VER_BASE" ]]; then
    _fail "XVER-00: cannot read HASSIO_VERSION_URL from hassio.mk (or the board's channel directory) — the version chain cannot be checked against the source the build actually uses"
    STABLE_JSON=""
  else
    _pass "XVER-00: version source derived from hassio.mk: ${_VER_BASE}"
    STABLE_JSON="$(curl -sf "${_VER_BASE}stable.json" 2>/dev/null || true)"
    # The channel THIS BUILD declares — not always stable. XVER-03/04/05/08 are
    # invariants of the FLEET channel and stay on stable.json; XVER-06/07 compare
    # the BUILD against a channel and must use the build's own, or a canary build
    # fails a check that is asking the wrong question (measured on rc6,
    # 2026-08-24: XVER-07 red because a beta build carried supervisor 2025.11.4.7
    # while stable.json declared 4.6 — both correct, the comparison was not).
    # Read from the SOURCE ROOT, not from the current directory. The first
    # version of this used a relative path with `2>/dev/null`, so on the builder
    # — where the suite does not run from the checkout — both greps found
    # nothing, BUILD_CHANNEL silently stayed "stable", and XVER-07 then compared
    # a beta build against stable.json and failed. Measured on the rc7 bake,
    # 2026-08-24: the fix for a wrong comparison introduced a wrong comparison.
    #
    # A default substituted for a value that could not be read is exactly the
    # shape that turns a config error into an invisible one, so this now fails
    # closed: an undeterminable channel is empty, and the checks below refuse to
    # compare rather than assume.
    _defcfg="${SRC:+$_RBT_DEFCONFIG}"
    BUILD_CHANNEL=""
    if [[ -n "$_defcfg" && -f "$_defcfg" ]]; then
      if grep -q "^BR2_PACKAGE_HASSIO_CHANNEL_BETA=y" "$_defcfg"; then
        BUILD_CHANNEL="beta"
      elif grep -q "^BR2_PACKAGE_HASSIO_CHANNEL_DEV=y" "$_defcfg"; then
        BUILD_CHANNEL="dev"
      else
        BUILD_CHANNEL="stable"
      fi
    fi
    # The file the bake READ is not always the channel's name: an -rcN of the 1.6 line on
    # channel stable bakes from rc.json (#1610) while devices keep polling stable.json.
    # Ask the one definition of that rule, the script hassio.mk itself calls, instead of
    # re-deriving it here (measured 2026-11-07 on the BOSv1.6.0-rc4 bake: XVER-06/07
    # compared an rc.json bake against stable.json and failed). On a tree without the
    # script (lines before #1610) the bake file is the channel name, as before. If the
    # script exists but cannot answer, the comparison refuses rather than guesses.
    # The script lives in the GA external tree (hassio.mk calls it via BR2_EXTERNAL_GA_HAOS_PATH).
    _bsf="${BR2EXT_NETBIRD:-${_RBT_ROOT:-}/${GA_LAYER_DIR:-buildroot-external}}/package/hassio/bake-source-file.sh"
    _rbt_rel="${GA_RELEASE:-$(head -1 "${TARGET}/etc/ga-release" 2>/dev/null | tr -d '[:space:]')}"
    BAKE_FILE="$BUILD_CHANNEL"
    _bsf_patch="$(ls "${_bsf%/package/hassio/bake-source-file.sh}"/patches-haos/*-ga-hassio-rc-bake-source.patch 2>/dev/null | head -1)"
    if [[ -n "$BUILD_CHANNEL" ]] && { [[ -f "$_bsf" ]] || [[ -n "$_bsf_patch" ]]; }; then
      # this tree bakes through the rule, so the rule MUST answer here too (no silent fallback)
      if [[ -f "$_bsf" ]]; then
        BAKE_FILE="$(sh "$_bsf" "$_rbt_rel" "$BUILD_CHANNEL" 2>/dev/null || true)"
      else
        echo "  NOTE: hassio.mk uses bake-source-file.sh but it is not at $_bsf — XVER-06/07 refuse to compare" >&2
        BAKE_FILE=""
      fi
    fi
    if [[ -z "$BUILD_CHANNEL" || -z "$BAKE_FILE" ]]; then
      BUILD_CHANNEL_JSON=""
    elif [[ "$BAKE_FILE" == "stable" ]]; then
      BUILD_CHANNEL_JSON="$STABLE_JSON"
    else
      BUILD_CHANNEL_JSON="$(curl -sf "${_VER_BASE}${BAKE_FILE}.json" 2>/dev/null || true)"
    fi
    CH_CORE="$(echo "$BUILD_CHANNEL_JSON" | jq -r '.core // "unknown"')"
    CH_SUP="$(echo "$BUILD_CHANNEL_JSON" | jq -r '.supervisor // "unknown"')"
  fi

  if [[ -n "$STABLE_JSON" ]]; then
    STABLE_CORE="$(echo "$STABLE_JSON" | jq -r '.core // "unknown"')"
    STABLE_SUP="$(echo "$STABLE_JSON" | jq -r '.supervisor // "unknown"')"
    STABLE_CORE_IMG="$(echo "$STABLE_JSON" | jq -r '.images.core // "unknown"')"
    STABLE_SUP_IMG="$(echo "$STABLE_JSON" | jq -r '.images.supervisor // "unknown"')"
    STABLE_CORE_TINKER="$(echo "$STABLE_JSON" | jq -r '.homeassistant.tinker // "unknown"')"

    # XVER-01: stable.json core is an HA calver. An upstream image carries the
    # plain 3-part tag (YYYY.MM.PATCH). The GA armv7 build adds a 4th `.N` GA
    # rebuild counter since 2026.8.2.1 (2026-09-30, same Core, rebuilt image),
    # so `.N` is accepted ONLY together with the GA image — an upstream image
    # has no such tag. Was 3-part only, which went red the first time stable.json
    # carried the GA build (BOSv1.4.0-rc5 candidate, 2026-10-06); every
    # promotion of the GA Core to stable would have hit it.
    if [[ "$STABLE_CORE" =~ ^[0-9]{4}\.[0-9]+\.[0-9]+$ ]]; then
      _pass "XVER-01: stable.json core is a 3-part calver: $STABLE_CORE"
    elif [[ "$STABLE_CORE" =~ ^[0-9]{4}\.[0-9]+\.[0-9]+\.[0-9]+$ && "$STABLE_CORE_IMG" == ghcr.io/greenautarky/home-assistant-armv7 ]]; then
      _pass "XVER-01: stable.json core is a GA-build calver on the GA image: $STABLE_CORE"
    else
      _fail "XVER-01: stable.json core $STABLE_CORE on image $STABLE_CORE_IMG is not an HA calver (YYYY.MM.PATCH; a .N suffix only on ghcr.io/greenautarky/home-assistant-armv7)"
    fi

    # XVER-02 (V1.2-clean): stable.json supervisor is a GA-fork calver. The
    # Supervisor stays a GA fork (permanent armv7 fork), so it keeps the
    # 4-part `.N` GA build counter — currently 2025.11.5.2.
    if [[ "$STABLE_SUP" =~ ^[0-9]{4}\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      _pass "XVER-02: stable.json supervisor is a GA-fork calver: $STABLE_SUP"
    else
      _fail "XVER-02: stable.json supervisor is NOT a 4-part GA-fork calver: $STABLE_SUP (expected YYYY.MM.PATCH.N)"
    fi

    # XVER-03 (2026-09-28): the channel this build bakes from must name the GA
    # armv7 Core build — upstream stopped building armv7 Core in late 2025.
    # It used to assert stock upstream on stable.json, which says nothing about
    # a beta or dev bake and would refuse the promotion. Only the baked channel is
    # asserted; stable may lag until it is promoted.
    CH_CORE_IMG="$(echo "${BUILD_CHANNEL_JSON:-}" | jq -r '.images.core // "unknown"' 2>/dev/null || echo unknown)"
    [[ "$CH_CORE_IMG" == ghcr.io/greenautarky/home-assistant-${_RBT_ARCH} ]] \
      && _pass "XVER-03: ${BUILD_CHANNEL:-build}.json core image is the GA ${_RBT_ARCH} build: $CH_CORE_IMG" \
      || _fail "XVER-03: ${BUILD_CHANNEL:-build}.json core image is NOT the GA ${_RBT_ARCH} build: $CH_CORE_IMG"

    # XVER-04: stable.json supervisor image is greenautarky (GA fork stays)
    [[ "$STABLE_SUP_IMG" == *greenautarky* ]] \
      && _pass "XVER-04: stable.json supervisor image is greenautarky: $STABLE_SUP_IMG" \
      || _fail "XVER-04: stable.json supervisor image is NOT greenautarky: $STABLE_SUP_IMG"

    # XVER-05: stable.json core == tinker-specific core (no machine mismatch)
    [[ "$STABLE_CORE" == "$STABLE_CORE_TINKER" ]] \
      && _pass "XVER-05: stable.json core matches tinker: $STABLE_CORE" \
      || _fail "XVER-05: stable.json core ($STABLE_CORE) != tinker ($STABLE_CORE_TINKER)"

    # XVER-06: updater.json will use version.json core at build time; verify version.json core matches stable.json
    if [[ -f "$VER_JSON" ]]; then
      VJ_CORE="$(jq -r '.core // "unknown"' "$VER_JSON" 2>/dev/null)"
      if [[ -z "$BUILD_CHANNEL" ]]; then
        _fail "XVER-06: could not read the channel from the defconfig (SRC='${SRC:-}') — refusing to assume 'stable', which is NOT a pass"
      elif [[ -z "$BUILD_CHANNEL_JSON" ]]; then
        _fail "XVER-06: could not fetch ${BAKE_FILE:-${BUILD_CHANNEL}}.json — the comparison could not run, which is NOT a pass"
      elif [[ "$VJ_CORE" == "$CH_CORE" ]]; then
        _pass "XVER-06: version.json core ($VJ_CORE) matches ${BAKE_FILE}.json ($CH_CORE) — updater.json will be correct"
      else
        _fail "XVER-06: version.json core ($VJ_CORE) != ${BAKE_FILE}.json core ($CH_CORE)"
      fi
    else
      _skip "XVER-06" "version.json not found (full build needed)"
    fi

    # XVER-07: build version.json supervisor matches stable.json supervisor.
    # (XVER-06 already covers core; this catches a Supervisor desync — the
    # OS reads version.json from the same branch this stable.json is on.)
    if [[ -f "$VER_JSON" ]]; then
      BUILD_SUP="$(jq -r '.supervisor // "unknown"' "$VER_JSON" 2>/dev/null)"
      if [[ -z "$BUILD_CHANNEL" ]]; then
        _fail "XVER-07: could not read the channel from the defconfig (SRC='${SRC:-}') — refusing to assume 'stable', which is NOT a pass"
      elif [[ -z "$BUILD_CHANNEL_JSON" ]]; then
        _fail "XVER-07: could not fetch ${BAKE_FILE:-${BUILD_CHANNEL}}.json — the comparison could not run, which is NOT a pass"
      elif [[ "$BUILD_SUP" == "$CH_SUP" ]]; then
        _pass "XVER-07: build version.json supervisor ($BUILD_SUP) matches ${BAKE_FILE}.json ($CH_SUP)"
      else
        _fail "XVER-07: build version.json supervisor ($BUILD_SUP) != ${BAKE_FILE}.json ($CH_SUP)"
      fi
    else
      _skip "XVER-07" "build version.json not present (full build needed)"
    fi

    # XVER-08: No -ga.N pattern anywhere in stable.json (enforce calver).
    # AwesomeVersion treats a SemVer -ga.N suffix differently — it must
    # never appear; the GA build counter is the 4-part `.N` instead.
    if echo "$STABLE_JSON" | grep -qE '"[0-9]{4}\.[0-9]+\.[0-9]+-ga\.[0-9]+"'; then
      _fail "XVER-08: stable.json still contains a -ga.N version (must use .N calver)"
    else
      _pass "XVER-08: stable.json has no -ga.N versions (clean calver)"
    fi
  else
    _skip "XVER-01..08" "could not fetch stable.json from release/v1.2-rebuild (offline or network error)"
  fi

  # XVER-09/10: the image tells the Supervisor which haos-version branch to
  # poll. From GA Supervisor 2025.11.5.6 the Supervisor reads /etc/ga-version-url
  # inside its container (absent or invalid -> main, with a warning). Before,
  # the URL was build-time only and a device baked from candidate/stable-1.4
  # polled main at runtime. Two halves, both asserted here:
  #   XVER-09  the bake writes the file, from HASSIO_VERSION_URL itself — the
  #            REAL install recipe is evaluated (scripts/probe-ga-version-url.sh),
  #            never a copy of it;
  #   XVER-10  the launcher bind-mounts the host file read-only into the
  #            Supervisor container at the same path.
  # Source-level, no network: they run in CI on every PR.
  _GVU_PROBE_DIR="$(mktemp -d 2>/dev/null || echo "/tmp/gvu_probe_$$")"
  _GVU_MK="${HAOS_EXT_SRC}/package/hassio/hassio.mk"
  _GVU_URL="$(sed -n 's/^HASSIO_VERSION_URL[[:space:]]*?\?=[[:space:]]*"\([^"]*\)".*/\1/p' "$_GVU_MK" 2>/dev/null | head -1)"
  # + the board's channel directory (Odoo #2176 B1b; the same answer XVER-00 used)
  [[ -n "$_GVU_URL" ]] && _GVU_URL="${_GVU_URL}${_rbt_chdir:-}"
  if ! PROBE_BOARD="$_RBT_BOARD" PROBE_CHANNEL="${_rbt_chan_for_dir:-stable}" "${SRC}/scripts/probe-ga-version-url.sh" "$_GVU_MK" "$_GVU_PROBE_DIR" >/dev/null 2>"$_GVU_PROBE_DIR.err"; then
    _fail "XVER-09: hassio.mk's install recipe could not be evaluated: $(head -c 300 "$_GVU_PROBE_DIR.err")"
  elif [[ ! -f "$_GVU_PROBE_DIR/etc/ga-version-url" ]]; then
    _fail "XVER-09: hassio.mk installs no /etc/ga-version-url — a device would poll main whatever the image was baked from"
  else
    _gvu_val="$(cat "$_GVU_PROBE_DIR/etc/ga-version-url")"
    _gvu_lines="$(wc -l < "$_GVU_PROBE_DIR/etc/ga-version-url")"
    _gvu_mode="$(stat -c %a "$_GVU_PROBE_DIR/etc/ga-version-url" 2>/dev/null)"
    if [[ -z "$_GVU_URL" ]]; then
      _fail "XVER-09: no HASSIO_VERSION_URL in hassio.mk to compare /etc/ga-version-url with"
    elif [[ "$_gvu_val" != "$_GVU_URL" || "$_gvu_lines" != 1 ]]; then
      _fail "XVER-09: /etc/ga-version-url '$_gvu_val' ($_gvu_lines lines) is not exactly hassio.mk's HASSIO_VERSION_URL '$_GVU_URL'"
    elif [[ "$_gvu_val" != */ ]]; then
      _fail "XVER-09: /etc/ga-version-url '$_gvu_val' does not end with '/' — the Supervisor appends {channel}.json"
    elif [[ "$_gvu_mode" != 444 ]]; then
      _fail "XVER-09: /etc/ga-version-url is installed mode $_gvu_mode, not 0444 (read-only)"
    else
      _pass "XVER-09: the bake installs /etc/ga-version-url = HASSIO_VERSION_URL ($_gvu_val), mode 0444"
    fi
  fi
  rm -rf "$_GVU_PROBE_DIR" "$_GVU_PROBE_DIR.err"

  _GVU_LAUNCH="${HAOS_EXT_SRC}/rootfs-overlay/usr/sbin/haos-supervisor"
  # The create command, from `docker container create` to the image argument.
  _gvu_create="$(awk '/docker container create/{on=1} on{print} on && /SUPERVISOR_IMAGE\}:latest"/{exit}' "$_GVU_LAUNCH" 2>/dev/null)"
  if [[ -z "$_gvu_create" ]]; then
    _fail "XVER-10: no 'docker container create' block found in haos-supervisor — the check lost its subject"
  elif ! grep -qF '${GA_VERSION_URL_MOUNT}' <<<"$_gvu_create"; then
    _fail "XVER-10: the Supervisor container is created without \${GA_VERSION_URL_MOUNT} — /etc/ga-version-url never reaches the Supervisor"
  elif ! grep -qE '^[[:space:]]*GA_VERSION_URL_MOUNT="\$\(ga_version_url_mount\)"' "$_GVU_LAUNCH"; then
    _fail "XVER-10: GA_VERSION_URL_MOUNT is not set from ga_version_url_mount with its default path"
  elif ! grep -qF 'ga_version_url_mount() {' "$_GVU_LAUNCH" \
       || ! grep -qF ':/etc/ga-version-url:ro' "$_GVU_LAUNCH" \
       || ! { grep -qE '_ga_vu_src="\$\{1:-/etc/ga-version-url\}"' "$_GVU_LAUNCH" \
              || { grep -qE '_ga_vu_src="\$\{1:-\$\{GA_VERSION_URL_FILE\}\}"' "$_GVU_LAUNCH" \
                   && grep -qxF 'GA_VERSION_URL_FILE="/etc/ga-version-url"' "$_GVU_LAUNCH"; }; }; then
    _fail "XVER-10: ga_version_url_mount does not mount /etc/ga-version-url read-only at /etc/ga-version-url"
  else
    _pass "XVER-10: the Supervisor container gets -v /etc/ga-version-url:/etc/ga-version-url:ro"
  fi

else
  _skip "SRC-01..09" "source tree not found (expected /build or parent of output)"
  _skip "XVER-01..08" "source tree not found"
fi

# =========================================================================
# SSH-01..05: operator SSH key baked into image + seeded on first boot
# =========================================================================
# Why: the host SSH server (dropbear up to BOSv1.3.0-rc46, OpenSSH sshd
# after) carries `ConditionFileNotEmpty=/root/.ssh/authorized_keys`.
# /root/.ssh is bind-mounted from /mnt/overlay/root/.ssh (sdc7 overlay
# partition), which is EMPTY on a freshly-flashed device. Without an
# authorized_keys seed the bind mount shadows the rootfs default → the server
# never starts → port 22222 closed → device unreachable except via serial.
# Discovered live on KIB-SON-31 on 2026-05-27 — root cause of "device is up
# but SSH doesn't work after fresh flash".
#
# Source of truth: buildroot-external/rootfs-overlay/usr/share/ga-ssh/authorized_keys
# Seeded to:       /mnt/overlay/root/.ssh/authorized_keys (by haos-overlay)
# Bind-mounted to: /root/.ssh/authorized_keys (by root-.ssh.mount)

GA_SSH_AK="${TARGET}/usr/share/ga-ssh/authorized_keys"
HASSOS_OVERLAY_SH="${TARGET}/usr/libexec/haos-overlay"

# SSH-01: baked authorized_keys file present on rootfs.
if [[ -f "$GA_SSH_AK" ]]; then
  _pass "SSH-01: /usr/share/ga-ssh/authorized_keys baked on rootfs"
else
  _fail "SSH-01: /usr/share/ga-ssh/authorized_keys missing (fresh-flash devices will have NO SSH access)"
fi

# SSH-02: file is non-empty and contains at least one valid OpenSSH pubkey.
# Lines starting with # or blank are ignored (the file uses # for comments).
if [[ -f "$GA_SSH_AK" ]]; then
  PUBKEY_COUNT=$(grep -cE '^(ssh-rsa|ssh-ed25519|ssh-dss|ecdsa-sha2-) ' "$GA_SSH_AK" 2>/dev/null || echo 0)
  if [[ "${PUBKEY_COUNT}" -ge 1 ]]; then
    _pass "SSH-02: ${PUBKEY_COUNT} valid OpenSSH pubkey(s) in authorized_keys"
  else
    _fail "SSH-02: no valid OpenSSH pubkey lines found in $GA_SSH_AK"
  fi
fi

# SSH-03: file world-readable + root-owned (it gets copied to a 0600 file
# at runtime; the source itself only needs to be readable by the script).
if [[ -f "$GA_SSH_AK" ]]; then
  PERMS=$(stat -c '%a' "$GA_SSH_AK" 2>/dev/null)
  # 644 (or 444 read-only) is fine; anything more permissive is fine for a public key
  # but we want to flag if it's writable by group/world (security hygiene).
  case "$PERMS" in
    644|640|444|440|600|400) _pass "SSH-03: authorized_keys perms $PERMS (safe)" ;;
    *)                       _fail "SSH-03: authorized_keys perms $PERMS (unexpected — check umask)" ;;
  esac
fi

# SSH-04: haos-overlay copies the file into /mnt/overlay/root/.ssh on first boot.
# Guarded by `[ ! -f ... ]` (idempotent — preserves operator edits).
if [[ -f "$HASSOS_OVERLAY_SH" ]]; then
  if grep -q '/usr/share/ga-ssh/authorized_keys' "$HASSOS_OVERLAY_SH" 2>/dev/null \
     && grep -q '/mnt/overlay/root/.ssh/authorized_keys' "$HASSOS_OVERLAY_SH" 2>/dev/null; then
    _pass "SSH-04: haos-overlay seeds /mnt/overlay/root/.ssh/authorized_keys"
  else
    _fail "SSH-04: haos-overlay missing the SSH-key seed block"
  fi
  # SSH-04b: the copy is guarded (idempotent) — never clobbers operator additions.
  if grep -B1 '/mnt/overlay/root/.ssh/authorized_keys' "$HASSOS_OVERLAY_SH" 2>/dev/null \
       | grep -q '!\s*-f' ; then
    _pass "SSH-04b: haos-overlay seed is guarded (never overwrites existing)"
  else
    _fail "SSH-04b: haos-overlay seed missing the [ ! -f ] guard (will overwrite operator edits on every boot)"
  fi
else
  _fail "SSH-04: haos-overlay script missing at $HASSOS_OVERLAY_SH"
fi

# =========================================================================
# SSH-05..07 — ADR-0019: is this image on the access plane it claims to be?
# =========================================================================
# The CONTRACTS below are pinned constants. Only WHICH contract applies comes
# from the image's own /etc/ga-release — and GA-REL-03 already ties that to
# version.yaml, so the selector cannot drift on its own.
#
# Both planes assert something, so no image slips between them: an image below
# the cut must still carry the pre-cut contract, and an image at or above it
# must carry the certificate contract. SSH-06 is the comparison itself — the
# build-time twin of what fleet-manager does per device.

# The pre-cut fleet-wide operator key. Pinned as a fingerprint: reading the
# expectation out of the file under inspection would make a wrong file green.
GA_LEGACY_FLEET_KEY_FP="SHA256:T+Pt2vUEG+lYv0t5qTMdFyd2Kchx6mjkOR3YZaVqcjE"
SSH_CUT_TRIPLE="1.4.0"

# The placeholder the CA public key ships as until the key ceremony has
# happened. An image must never leave the build with this in it.
GA_CA_PLACEHOLDER="PLACEHOLDER-REPLACE-AT-KEY-CEREMONY"

GA_SSHD_CONFIG_T="${TARGET}/etc/ssh/sshd_config"
GA_CA_PUB_T="${TARGET}/etc/ssh/ga_user_ca.pub"
# The shared plane's no-orphan-listener invariant lives in the unit drop-in of
# WHICHEVER server serves port 22222: dropbear's up to BOSv1.3.0-rc46, sshd's
# after the swap (ADR-0019 step 1). Either satisfies SSH-05 — the invariant is
# about the condition, not the daemon. An image carrying BOTH is a mistake
# (two servers, one port) and is refused below.
DROPBEAR_UNIT="${TARGET}/usr/lib/systemd/system/dropbear.service.d/hassos.conf"
SSHD_UNIT="${TARGET}/usr/lib/systemd/system/sshd.service.d/hassos.conf"

# ---- helpers -------------------------------------------------------------
# "1.4.0" <= "$1" ?  (numeric, field by field; -rcN already stripped)
_ssh_ge_cut() {
  local a b
  IFS=. read -r a1 a2 a3 <<< "$1"
  IFS=. read -r b1 b2 b3 <<< "$SSH_CUT_TRIPLE"
  (( a1 != b1 )) && { (( a1 > b1 )); return; }
  (( a2 != b2 )) && { (( a2 > b2 )); return; }
  (( a3 >= b3 ))
}

# Does the baked authorized_keys still carry the pre-cut fleet key?
_ssh_legacy_key_present() {
  local ak="$1" line fp tmp
  [[ -r "$ak" ]] || return 1
  tmp="$(mktemp)"
  # `|| [[ -n $line ]]` — a last line with no trailing newline is otherwise
  # dropped, and that is exactly where a hand-edited key tends to sit.
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ -z "$line" || "$line" == \#* ]] && continue
    printf '%s\n' "$line" > "$tmp"
    fp="$(ssh-keygen -lf "$tmp" 2>/dev/null | awk '{print $2}')"
    if [[ "$fp" == "$GA_LEGACY_FLEET_KEY_FP" ]]; then rm -f "$tmp"; return 0; fi
  done < "$ak"
  rm -f "$tmp"
  return 1
}

# The files sshd actually reads: the main config, plus the drop-ins it
# INCLUDES. A drop-in that sshd_config does not include is dead text — counting
# it would make the gate green on a directive the daemon never sees (the
# certificate plane arrives as a drop-in since ADR-0019 step 2).
GA_SSHD_DROPIN_DIR_T="${TARGET}/etc/ssh/sshd_config.d"
_ssh_includes_dropins() {
  [[ -r "$GA_SSHD_CONFIG_T" ]] || return 1
  grep -qE '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/\*\.conf[[:space:]]*$' "$GA_SSHD_CONFIG_T"
}
_ssh_effective_cfgs() {
  [[ -r "$GA_SSHD_CONFIG_T" ]] && printf '%s\n' "$GA_SSHD_CONFIG_T"
  if _ssh_includes_dropins; then
    local f
    for f in "$GA_SSHD_DROPIN_DIR_T"/*.conf; do [[ -r "$f" ]] && printf '%s\n' "$f"; done
  fi
  return 0
}
_ssh_directive() {  # <keyword> — succeeds if any effective config sets it
  local f
  while IFS= read -r f; do
    grep -qE "^[[:space:]]*$1[[:space:]]+" "$f" && return 0
  done < <(_ssh_effective_cfgs)
  return 1
}
_ssh_ca_configured() { _ssh_directive TrustedUserCAKeys; }

# ---- which plane does the image DECLARE? ---------------------------------
GA_REL_FOR_SSH="$(head -1 "${TARGET}/etc/ga-release" 2>/dev/null | tr -d '\r\n')"
SSH_DECLARED_PLANE=""
if [[ "$GA_REL_FOR_SSH" =~ ^BOSv([0-9]+\.[0-9]+\.[0-9]+)(-(rc|dev)[0-9]+)?$ ]]; then
  if _ssh_ge_cut "${BASH_REMATCH[1]}"; then SSH_DECLARED_PLANE="ca"; else SSH_DECLARED_PLANE="shared"; fi
fi

# ---- which plane is the image BY CONTENT? --------------------------------
SSH_CONTENT_PLANE="shared"
if ! _ssh_legacy_key_present "$GA_SSH_AK" && _ssh_ca_configured; then
  SSH_CONTENT_PLANE="ca"
fi

# SSH-05: whichever plane the image is on by content, the matching
# no-orphan-listener invariant must hold. A device that listens on 22222 with
# nothing authorised is the failure both planes are guarding against.
if [[ "$SSH_CONTENT_PLANE" == "shared" ]]; then
  if [[ -f "$DROPBEAR_UNIT" && -f "$SSHD_UNIT" ]]; then
    _fail "SSH-05: image carries BOTH a dropbear and an sshd drop-in — two servers for one port; the swap is half done"
  elif [[ -f "$SSHD_UNIT" ]]; then
    grep -qE '^ConditionFileNotEmpty=/root/\.ssh/authorized_keys' "$SSHD_UNIT" \
      && _pass "SSH-05: sshd unit gates on authorized_keys (no orphan-listener risk)" \
      || _fail "SSH-05: sshd ConditionFileNotEmpty=/root/.ssh/authorized_keys missing — SSH could listen with no keys!"
  elif [[ -f "$DROPBEAR_UNIT" ]]; then
    grep -qE '^ConditionFileNotEmpty=/root/\.ssh/authorized_keys' "$DROPBEAR_UNIT" \
      && _pass "SSH-05: dropbear unit still gates on authorized_keys (no orphan-listener risk)" \
      || _fail "SSH-05: dropbear ConditionFileNotEmpty=/root/.ssh/authorized_keys removed — SSH could listen with no keys!"
  else
    _fail "SSH-05: image is on the shared plane but neither the dropbear nor the sshd unit drop-in exists"
  fi
else
  if _ssh_directive AuthorizedPrincipalsFile; then
    _pass "SSH-05: sshd scopes certificates per device (AuthorizedPrincipalsFile set)"
  else
    _fail "SSH-05: certificate plane without AuthorizedPrincipalsFile — one cert would open EVERY device"
  fi
fi

# SSH-08: the server the image actually ships (ADR-0019 step 1). Only when
# the sshd drop-in is what serves the shared plane — a dropbear image is not
# held to this. Four things, each of which has a concrete fresh-device failure
# behind it: sshd itself; ssh-keygen, which BOTH ga-sshd-prepare (host key)
# and ga-ssh-posture (fingerprinting authorized_keys) call at boot; the
# upstream `ssh-keygen -A` ExecStartPre cleared, or the unit tries to write
# host keys into the read-only /etc/ssh; and no second server left behind.
if [[ -f "$SSHD_UNIT" ]]; then
  _ssh08_bad=()
  [[ -x "${TARGET}/usr/sbin/sshd" ]]        || _ssh08_bad+=("/usr/sbin/sshd missing")
  [[ -x "${TARGET}/usr/bin/ssh-keygen" ]]   || _ssh08_bad+=("/usr/bin/ssh-keygen missing (ga-sshd-prepare and ga-ssh-posture need it)")
  [[ -x "${TARGET}/usr/libexec/ga-sshd-prepare" ]] || _ssh08_bad+=("/usr/libexec/ga-sshd-prepare missing")
  [[ -f "${TARGET}/usr/lib/systemd/system/sshd.service" ]] || _ssh08_bad+=("sshd.service unit missing")
  grep -qE '^ExecStartPre=$' "$SSHD_UNIT"   || _ssh08_bad+=("drop-in does not clear the upstream ExecStartPre (ssh-keygen -A would write into read-only /etc/ssh)")
  [[ -e "${TARGET}/usr/sbin/dropbear" ]]    && _ssh08_bad+=("/usr/sbin/dropbear still in the image — two servers for one port")
  [[ -e "${TARGET}/usr/lib/systemd/system/etc-dropbear.mount" ]] && _ssh08_bad+=("etc-dropbear.mount still in the image")
  [[ -e "${TARGET}/usr/libexec/gesftpserver" || -e "${TARGET}/usr/bin/gesftpserver" ]] && _ssh08_bad+=("gesftpserver still in the image (sshd carries internal-sftp)")
  if (( ${#_ssh08_bad[@]} == 0 )); then
    _pass "SSH-08: OpenSSH server complete — sshd, ssh-keygen, ga-sshd-prepare, upstream ExecStartPre cleared, no dropbear/gesftpserver left"
  else
    _fail "SSH-08: OpenSSH server incomplete — $(IFS='; '; echo "${_ssh08_bad[*]}")"
  fi
fi

# SSH-06: the comparison. Two sources claim the same truth about this image —
# what the release marker declares, and what the files actually are. Reporting
# them separately is the defect; a contradiction here is what a wrong bake
# looks like from the outside.
if [[ -z "$SSH_DECLARED_PLANE" ]]; then
  _fail "SSH-06: /etc/ga-release ('$GA_REL_FOR_SSH') is unreadable or malformed — cannot tell which SSH contract applies"
elif [[ "$SSH_DECLARED_PLANE" == "$SSH_CONTENT_PLANE" ]]; then
  _pass "SSH-06: release marker and image content agree on the SSH plane ($SSH_CONTENT_PLANE)"
elif [[ "$SSH_DECLARED_PLANE" == "ca" ]]; then
  _fail "SSH-06: $GA_REL_FOR_SSH promises the certificate plane but the image is on the shared one (legacy fleet key present and/or no TrustedUserCAKeys)"
else
  _fail "SSH-06: image is on the certificate plane but $GA_REL_FOR_SSH declares the shared one — the release marker is wrong"
fi

# SSH-07: on the certificate plane the CA public key must be real. A baked
# placeholder means sshd trusts a CA that cannot sign anything, so every
# certificate login fails and the only way in is the break-glass key — a
# fleet-wide outage that no earlier check would show.
if [[ "$SSH_CONTENT_PLANE" == "ca" ]]; then
  if [[ ! -s "$GA_CA_PUB_T" ]]; then
    _fail "SSH-07: certificate plane but $GA_CA_PUB_T is missing or empty"
  elif grep -q "$GA_CA_PLACEHOLDER" "$GA_CA_PUB_T"; then
    _fail "SSH-07: the user-CA public key is still the build placeholder — the key ceremony has not happened"
  elif ssh-keygen -lf "$GA_CA_PUB_T" >/dev/null 2>&1; then
    _pass "SSH-07: user-CA public key is baked and parses as a real key"
  else
    _fail "SSH-07: $GA_CA_PUB_T is not a valid OpenSSH public key"
  fi
fi

# SSH-09: the rest of the certificate plane (ADR-0019 step 2). Each item has a
# concrete failure behind it that no other check sees:
#   * authorized_keys must hold EXACTLY ONE key — the break-glass key. A second
#     line is a static key nobody inventoried; zero lines means sshd never
#     starts (ConditionFileNotEmpty) and the device has no SSH at all.
#   * the principals bind mount and its writers must be in the image, or no
#     certificate is ever accepted and break-glass becomes the routine door.
if [[ "$SSH_CONTENT_PLANE" == "ca" ]]; then
  _ssh09_bad=()
  _ssh09_keys=0
  if [[ -r "$GA_SSH_AK" ]]; then
    _ssh09_keys=$(grep -cE '^(ssh-ed25519|sk-ssh-ed25519@openssh\.com|ecdsa-sha2-|sk-ecdsa-sha2-|ssh-rsa) ' "$GA_SSH_AK" || true)
  fi
  [[ "$_ssh09_keys" == "1" ]] || _ssh09_bad+=("baked authorized_keys holds ${_ssh09_keys} keys, want exactly 1 (break-glass)")
  [[ -f "${TARGET}/usr/lib/systemd/system/etc-ssh-principals.mount" ]] || _ssh09_bad+=("etc-ssh-principals.mount missing")
  [[ -x "${TARGET}/usr/libexec/ga-ssh-principals" ]]        || _ssh09_bad+=("/usr/libexec/ga-ssh-principals missing")
  [[ -x "${TARGET}/usr/libexec/ga-ssh-principal-label" ]]   || _ssh09_bad+=("/usr/libexec/ga-ssh-principal-label missing")
  grep -qs 'ga-ssh-principals' "${TARGET}/usr/libexec/ga-sshd-prepare" || _ssh09_bad+=("ga-sshd-prepare does not write the anchor principal")
  if (( ${#_ssh09_bad[@]} == 0 )); then
    _pass "SSH-09: certificate plane complete — one break-glass key, principals mount and writers present"
  else
    _fail "SSH-09: certificate plane incomplete — $(IFS='; '; echo "${_ssh09_bad[*]}")"
  fi
fi

# SSH-10: the certificate plane holds on a device updated over the air, not
# only on a fresh flash. Such a device keeps the overlay authorized_keys its
# first image wrote (seeded only when absent), so the baked seed never reaches
# it. The plane therefore has to be enforced by what sshd reads, in the image:
#   * the FIRST AuthorizedKeysFile is the baked break-glass file (sshd takes
#     the first value it reads; the drop-ins are Included before the main
#     file's own line);
#   * RevokedKeys names a baked list that holds the pre-cut fleet key (pinned
#     fingerprint above, never read from the list) and not the break-glass key;
#   * the sshd unit's start condition names that same baked file, reset from
#     the overlay path hassos.conf sets (a drop-in sorting after it).
_ssh_first_value() {  # <keyword> — first value in sshd read order (drop-ins, then main)
  local f v
  if _ssh_includes_dropins; then
    for f in "$GA_SSHD_DROPIN_DIR_T"/*.conf; do
      [[ -r "$f" ]] || continue
      v="$(sed -nE "s/^[[:space:]]*$1[[:space:]]+(.+)$/\\1/Ip" "$f" | head -1)"
      [[ -n "$v" ]] && { printf '%s\n' "$v"; return 0; }
    done
  fi
  [[ -r "$GA_SSHD_CONFIG_T" ]] && sed -nE "s/^[[:space:]]*$1[[:space:]]+(.+)$/\\1/Ip" "$GA_SSHD_CONFIG_T" | head -1
  return 0
}
if [[ "$SSH_CONTENT_PLANE" == "ca" ]]; then
  _ssh10_bad=()
  _ssh10_akf="$(_ssh_first_value AuthorizedKeysFile)"
  _ssh10_akf_first="${_ssh10_akf%% *}"
  [[ "$_ssh10_akf_first" == "/usr/share/ga-ssh/authorized_keys" ]] \
    || _ssh10_bad+=("first AuthorizedKeysFile is '${_ssh10_akf_first:-<unset>}', want /usr/share/ga-ssh/authorized_keys (break-glass would not reach an OTA-updated device)")
  _ssh10_rk="$(_ssh_first_value RevokedKeys)"
  if [[ -z "$_ssh10_rk" || "$_ssh10_rk" == "none" ]]; then
    _ssh10_bad+=("no RevokedKeys — the pre-cut key in an OTA-updated overlay would authenticate")
  elif [[ ! -s "${TARGET}${_ssh10_rk}" ]]; then
    _ssh10_bad+=("RevokedKeys names ${_ssh10_rk}, which is missing or empty in the image (sshd refuses every key then)")
  else
    _ssh_legacy_key_present "${TARGET}${_ssh10_rk}" \
      || _ssh10_bad+=("revocation list ${_ssh10_rk} does not hold the pre-cut fleet key")
    if [[ -r "$GA_SSH_AK" ]] && grep -qxF "$(awk '/^(ssh-|ecdsa-|sk-)/{print $1" "$2; exit}' "$GA_SSH_AK")" "${TARGET}${_ssh10_rk}"; then
      _ssh10_bad+=("the break-glass key is on the revocation list")
    fi
  fi
  _ssh10_unit="${TARGET}/usr/lib/systemd/system/sshd.service.d/zz-ga-cert-plane.conf"
  if [[ ! -r "$_ssh10_unit" ]]; then
    _ssh10_bad+=("sshd unit drop-in zz-ga-cert-plane.conf missing (sshd would gate on the overlay file)")
  elif ! grep -qx 'ConditionFileNotEmpty=' "$_ssh10_unit" \
       || [[ "$(sed -nE 's/^ConditionFileNotEmpty=(.+)$/\1/p' "$_ssh10_unit")" != "$_ssh10_akf_first" ]]; then
    _ssh10_bad+=("sshd unit start condition does not reset to the first AuthorizedKeysFile")
  fi
  if (( ${#_ssh10_bad[@]} == 0 )); then
    _pass "SSH-10: certificate plane holds on an OTA-updated overlay — baked break-glass file read first, pre-cut key revoked, sshd gated on the file it reads"
  else
    _fail "SSH-10: certificate plane does not hold on an OTA-updated overlay — $(IFS='; '; echo "${_ssh10_bad[*]}")"
  fi
fi

# =========================================================================
# BS-RETRY-01..02: ga-bootstrap exponential-backoff retry for `ha store add`
# =========================================================================
# Commit 9b6c28198. First-boot `ha store add` is racy because the
# Supervisor's git clone can fail post-API-success ("invalid HEAD",
# exit 128) within the first 1-2 minutes. Retry sequence: 0 / 10 / 30 / 60 /
# 120 / 240 = ~8 min budget. Regression-guard so a later edit doesn't
# silently drop the retry.

if [[ -f "$GA_BOOTSTRAP" ]]; then
  # BS-RETRY-01: exponential-backoff retry sequence is present. Accept
  # EITHER the literal `for pre_sleep in 0 10 30 60 120 240` (= old
  # rootfs ga-bootstrap pattern) OR the v1.2.0+ Tier-2 pattern of
  # `BACKOFF_SEQUENCE="${BACKOFF_SEQUENCE:-0 10 30 60 120 240}"` with
  # the loop using `$BACKOFF_SEQUENCE`. The env-overridable form is
  # the preferred shape — it keeps the production budget identical AND
  # lets tests run in seconds by overriding the env var.
  if grep -qE 'for[[:space:]]+pre_sleep[[:space:]]+in[[:space:]]+0[[:space:]]+10[[:space:]]+30[[:space:]]+60[[:space:]]+120[[:space:]]+240' "$GA_BOOTSTRAP"; then
    _pass "BS-RETRY-01: ga-bootstrap has literal exponential-backoff retry (0 10 30 60 120 240)"
  elif grep -qE 'BACKOFF_SEQUENCE=.*0[[:space:]]+10[[:space:]]+30[[:space:]]+60[[:space:]]+120[[:space:]]+240' "$GA_BOOTSTRAP" \
       && grep -qE 'for[[:space:]]+pre_sleep[[:space:]]+in[[:space:]]+\$BACKOFF_SEQUENCE' "$GA_BOOTSTRAP"; then
    _pass "BS-RETRY-01: ga-bootstrap has env-overridable exponential-backoff retry (BACKOFF_SEQUENCE default 0 10 30 60 120 240)"
  else
    _fail "BS-RETRY-01: ga-bootstrap exponential-backoff sequence missing/changed (neither literal nor BACKOFF_SEQUENCE env-var pattern)"
  fi
  # BS-RETRY-02: success requires BOTH 'ha store add' OK AND the repo
  # actually appearing in the store. The Supervisor clones asynchronously
  # so a 0 exit-code is not trust-worthy on its own (memory note in the
  # script's comment + commit body).
  if grep -qE 'addon_repo_present' "$GA_BOOTSTRAP" \
     && grep -qE 'ha[[:space:]]+store[[:space:]]+add' "$GA_BOOTSTRAP"; then
    _pass "BS-RETRY-02: ga-bootstrap verifies addon_repo_present after ha store add"
  else
    _fail "BS-RETRY-02: ga-bootstrap missing addon_repo_present verification"
  fi
fi

# =========================================================================
# BS-JQ-01: ga-bootstrap addon_installed tests version VALUE, not key
# =========================================================================
# Commit feba8fa12. Old code `grep -q '"version"'` matched the JSON key
# (always present, value can be null on uninstalled addons) → addon_installed
# always returned true → ga_manager appeared "installed" pre-install and the
# install step was skipped. Fixed to jq with `.data.version // .version //
# empty`. Regression-guard so we don't slide back into the trap.

if [[ -f "$GA_BOOTSTRAP" ]]; then
  # The fix uses a `jq -r` extracting `.data.version // .version // empty`
  # (with a -e exit check) inside addon_installed. Match the pattern flexibly.
  if grep -qE 'addon_installed' "$GA_BOOTSTRAP"; then
    if grep -qE '\.data\.version[[:space:]]*//[[:space:]]*\.version' "$GA_BOOTSTRAP" \
       || grep -qE 'jq[[:space:]]+-[er]+[^|]+\.data\.version' "$GA_BOOTSTRAP"; then
      _pass "BS-JQ-01: ga-bootstrap addon_installed checks version VALUE via jq (.data.version // .version)"
    else
      _fail "BS-JQ-01: ga-bootstrap addon_installed missing the version-value jq pattern (regression to key-only check?)"
    fi
    # BS-JQ-02: must NOT be the buggy `grep -q '\"version\"'` pattern alone
    # for addon_installed determination.
    if grep -B2 'addon_installed' "$GA_BOOTSTRAP" 2>/dev/null | grep -qE "grep -q '\"version\"'" ; then
      _fail "BS-JQ-02: ga-bootstrap addon_installed still uses old grep -q '\"version\"' (matches the KEY, not the value)"
    else
      _pass "BS-JQ-02: ga-bootstrap addon_installed does not use the broken grep -q '\"version\"' pattern"
    fi
  fi
fi

# =========================================================================
# NB-INT-01: NetBird binary on rootfs embeds expected version
# =========================================================================
# Commit 11038a1ef. Build-side `verify_build_integrity` used to pipe netbird
# through `strings` before grep — strings can skip non-loadable ELF sections
# and silently miss the Go `-X version.version=` constant, causing a false
# FAIL that aborts the build. Fixed to `grep -qaF` (raw whole-file). This
# test additionally asserts the version IS embedded in the rootfs binary,
# so a regression to the broken pattern OR a missing version-injection
# surfaces here too.

NB_BIN="${TARGET}/usr/bin/netbird"
if [[ -x "$NB_BIN" ]]; then
  # Pull the expected NETBIRD_TAG from scripts/ga_build.sh and let bash
  # do parameter-expansion. ga_build.sh's line is the defensive form
  # `NETBIRD_TAG="${NETBIRD_TAG:-v0.66.2}"`, so awk-and-strip-quotes leaves
  # the literal `${...}` text in the buffer and grep then never matches.
  # Sourcing the line into a subshell gives us the real value regardless
  # of which of {literal, defensive-default, quoted, unquoted} form is used.
  NB_EXPECTED=""
  if [[ -n "${SRC:-}" && -f "${SRC}/scripts/ga_build.sh" ]]; then
    NB_EXPECTED=$(
      unset NETBIRD_TAG
      # shellcheck source=/dev/null
      eval "$(grep -E '^NETBIRD_TAG=' "${SRC}/scripts/ga_build.sh" | head -1)" 2>/dev/null
      printf '%s' "${NETBIRD_TAG#v}"
    )
  fi
  if [[ -n "$NB_EXPECTED" ]]; then
    if grep -qaF "$NB_EXPECTED" "$NB_BIN" 2>/dev/null; then
      _pass "NB-INT-01: NetBird rootfs binary embeds version $NB_EXPECTED (via grep -qaF, not strings)"
    else
      _fail "NB-INT-01: NetBird rootfs binary does NOT embed expected version $NB_EXPECTED"
    fi
  else
    _skip "NB-INT-01" "could not determine NETBIRD_TAG from scripts/ga_build.sh"
  fi
else
  _skip "NB-INT-01" "NetBird binary not present on rootfs (build incomplete?)"
fi

# NB-INT-02: scripts/ga_build.sh must NOT regress to `strings | grep` for
# the version check (the gotcha that caused the false-FAIL in commit 11038a1).
if [[ -n "${SRC:-}" && -f "${SRC}/scripts/ga_build.sh" ]]; then
  # Look in the verify_build_integrity function area for the BAD pattern.
  if grep -qE 'strings[[:space:]]+"\$nb"[[:space:]]*\|[[:space:]]*grep' "${SRC}/scripts/ga_build.sh"; then
    _fail "NB-INT-02: scripts/ga_build.sh regressed to 'strings | grep' for NetBird version (silently misses sections — re-fix per 11038a1ef)"
  else
    _pass "NB-INT-02: scripts/ga_build.sh uses grep -a directly for NetBird version (no strings-pipe regression)"
  fi
fi

# =========================================================================
# NB-REG-01..05: NetBird auto-register on first boot
# =========================================================================
# Source-of-truth + machinery for the OS-baked NetBird registration.
# Replaces ga-flasher-py stage 40 for the fleet-default registration path.
NB_REG_SCRIPT="${TARGET}/usr/libexec/ga-netbird-register"
NB_REG_UNIT="${TARGET}/usr/lib/systemd/system/ga-netbird-register.service"
NB_REG_KEY="${TARGET}/usr/share/ga-netbird/setup-key"

if [[ -x "$NB_REG_SCRIPT" ]]; then
  _pass "NB-REG-01: ga-netbird-register script present + executable"
else
  _fail "NB-REG-01: ga-netbird-register script missing or not executable at $NB_REG_SCRIPT"
fi

if [[ -f "$NB_REG_UNIT" ]]; then
  # The key may come from the boot partition (/mnt/boot/ga-netbird-setup-key)
  # or the baked path, so no ConditionPathExists on either: a skipped unit is
  # silent, and "no key" must be loud (the script exits 78 at err priority,
  # RestartPreventExitStatus=78 keeps that from looping). Host test of the
  # script itself: tests/ga_tests/netbird_reg/selftest.sh.
  if ! grep -q '^ConditionPathExists=' "$NB_REG_UNIT" \
     && grep -qx 'RequiresMountsFor=/mnt/boot' "$NB_REG_UNIT" \
     && grep -qx 'RestartPreventExitStatus=78' "$NB_REG_UNIT"; then
    _pass "NB-REG-02: ga-netbird-register.service runs without a key-path condition, after /mnt/boot, no restart on 78 (no key)"
  else
    _fail "NB-REG-02: ga-netbird-register.service needs: no ConditionPathExists, RequiresMountsFor=/mnt/boot, RestartPreventExitStatus=78"
  fi
  grep -qE '^Restart=on-failure' "$NB_REG_UNIT" \
    && _pass "NB-REG-03: ga-netbird-register.service has Restart=on-failure (handles slow-network first boot)" \
    || _fail "NB-REG-03: ga-netbird-register.service missing Restart=on-failure"
else
  _fail "NB-REG-02..03: ga-netbird-register.service unit not present at $NB_REG_UNIT"
fi

if [[ -L "${TARGET}/etc/systemd/system/multi-user.target.wants/ga-netbird-register.service" ]]; then
  _pass "NB-REG-04: ga-netbird-register.service enabled (multi-user.target.wants symlink)"
else
  _fail "NB-REG-04: ga-netbird-register.service NOT enabled (no multi-user.target.wants symlink)"
fi

# NB-REG-05: the setup key is baked — fail-closed. One build mode (ADR-0027
# D9), so there is no image this may be missing from: without it a freshly-
# flashed device never joins the mesh. The post-build hook and the preflight
# refuse too; this checks the image. Size and mode only, never the value.
# Self-test: tests/gates/netbird_setup_key/selftest.sh
if [[ -f "$NB_REG_KEY" ]]; then
  PERMS=$(stat -c '%a' "$NB_REG_KEY" 2>/dev/null)
  SIZE=$(stat -c '%s' "$NB_REG_KEY" 2>/dev/null)
  if [[ "$PERMS" == "600" && "$SIZE" -gt 5 ]]; then
    _pass "NB-REG-05: setup-key file baked (mode 600, $SIZE bytes)"
  else
    _fail "NB-REG-05: setup-key baked but wrong perms ($PERMS) or empty ($SIZE bytes)"
  fi
else
  _fail "NB-REG-05: no setup-key baked at /usr/share/ga-netbird/setup-key — fresh-flash devices can never join the mesh"
fi

# =========================================================================
# AA-PIN-01..03: the Supervisor AppArmor profile is baked, pinned, and loaded
# from the baked copy (Odoo #1281, AA1 + AA2)
# =========================================================================
# The pin is buildroot-external/apparmor/hassio-supervisor.sha256 in the SOURCE
# tree, never derived from the image. verify-apparmor-profile.sh is the one
# rule (also used by hook 89 and the data partition pre-seed).
# Self-test: tests/gates/apparmor_pin/selftest.sh
AA_BAKED="${TARGET}/usr/share/ga-apparmor/hassio-supervisor"
AA_VERIFY="${SRC:+$SRC/buildroot-external/scripts/verify-apparmor-profile.sh}"
if [[ -z "$AA_VERIFY" || ! -x "$AA_VERIFY" ]]; then
  _fail "AA-PIN-01: verify-apparmor-profile.sh not found in the source tree (SRC='${SRC}') — the pin cannot be checked"
elif _aa_out="$("$AA_VERIFY" "$AA_BAKED" 2>&1)"; then
  _pass "AA-PIN-01: baked Supervisor AppArmor profile matches the pinned sha256"
else
  _fail "AA-PIN-01: ${_aa_out}"
fi

AA_SCRIPT="${TARGET}/usr/libexec/haos-apparmor"
if [[ -f "$AA_SCRIPT" ]] \
   && grep -qx 'BAKED_PROFILE="/usr/share/ga-apparmor/hassio-supervisor"' "$AA_SCRIPT" \
   && grep -qE '^if ! apparmor_parser -r -W -L "\$\{CACHE_DIR\}" "\$\{BAKED_PROFILE\}"' "$AA_SCRIPT" \
   && ! grep -qE 'curl|https?://' "$AA_SCRIPT"; then
  _pass "AA-PIN-02: haos-apparmor loads the Supervisor profile from the baked copy, downloads nothing"
else
  _fail "AA-PIN-02: haos-apparmor does not load /usr/share/ga-apparmor/hassio-supervisor, or still downloads (patch 0132 missing?)"
fi

# AA-PIN-03: a profile that fails to load must not take the Supervisor (and with
# it every add-on, incl. the fleet agent) down: keep upstream's soft ordering.
# Owner decision 2026-10-26: Wants= + a loud haos-apparmor error, no Requires=.
AA_UNIT="${TARGET}/usr/lib/systemd/system/haos-supervisor.service"
AA_HARD="$(cat "$AA_UNIT" "${TARGET}"/usr/lib/systemd/system/haos-supervisor.service.d/*.conf 2>/dev/null \
  | grep -E '^(Requires|BindsTo|Requisite|PartOf)=.*haos-apparmor\.service' || true)"
if [[ -f "$AA_UNIT" ]] && grep -qE '^Wants=.*haos-apparmor\.service' "$AA_UNIT" \
   && grep -qE '^After=.*haos-apparmor\.service' "$AA_UNIT" && [[ -z "$AA_HARD" ]]; then
  _pass "AA-PIN-03: haos-supervisor.service wants + orders after haos-apparmor.service, no hard dependency"
else
  _fail "AA-PIN-03: haos-supervisor.service must Wants=/After= haos-apparmor.service and must not Requires=/BindsTo= it (${AA_HARD:-Wants/After missing})"
fi

# =========================================================================
# HA-INIT-01..06: ga-ha-init first-boot HA configuration
# =========================================================================
# DNS off / watchdog on / weather Met.no Berlin / timezone Europe/Berlin /
# write GA_ENV / set updater.json auto_update=false. Replaces fleet-wide
# parts of ga-flasher-py stage 69 + all of stage 92.
HA_INIT_SCRIPT="${TARGET}/usr/libexec/ga-ha-init"
HA_INIT_UNIT="${TARGET}/usr/lib/systemd/system/ga-ha-init.service"

if [[ -x "$HA_INIT_SCRIPT" ]]; then
  _pass "HA-INIT-01: ga-ha-init script present + executable"
else
  _fail "HA-INIT-01: ga-ha-init script missing or not executable at $HA_INIT_SCRIPT"
fi

# HA-INIT-02: script handles the fleet-wide settings it OWNS. Watchdog and
# weather/location were removed 2026-05-28 (watchdog → ga_manager converge
# step 8 since ga-ha-init runs before addons install; weather dropped — needs
# the owner account that doesn't exist at boot+85s). ga-ha-init now owns: DNS,
# timezone, auto_update.
if [[ -f "$HA_INIT_SCRIPT" ]]; then
  for needle in 'ha dns options' 'fallback=false' 'Europe/Berlin' 'auto_update'; do
    if grep -qF "$needle" "$HA_INIT_SCRIPT"; then
      _pass "HA-INIT-02: ga-ha-init touches '$needle'"
    else
      _fail "HA-INIT-02: ga-ha-init missing handling of '$needle'"
    fi
  done
fi

# HA-INIT-02b: timezone DUAL-CALL — script MUST call both the Supervisor
# API AND timedatectl. Either alone is insufficient:
#   - API alone: Supervisor accepts but doesn't propagate to systemd-timedated
#     for several minutes on fresh boot (info-API fields read null in that
#     window). Host stays UTC.
#   - timedatectl alone: Supervisor periodically re-syncs host tz from its
#     own in-memory state. If Supervisor's intent != Berlin, ~90s later
#     Supervisor reverts host to Luxembourg/UTC.
# Caught live KIB-SON-31 Build #5 reflash 2026-05-27.
if [[ -f "$HA_INIT_SCRIPT" ]]; then
  # Strip comments first so we only check executable code.
  HA_INIT_CODE=$(grep -vE '^[[:space:]]*#' "$HA_INIT_SCRIPT")
  if grep -qE 'supervisor options.*--timezone' <<<"$HA_INIT_CODE"; then
    _pass "HA-INIT-02b: tz uses 'ha supervisor options --timezone' (Supervisor intent)"
  else
    _fail "HA-INIT-02b: tz missing Supervisor API call — Supervisor would revert any timedatectl set"
  fi
  if grep -qE 'timedatectl set-timezone' <<<"$HA_INIT_CODE"; then
    _pass "HA-INIT-02b: tz uses 'timedatectl set-timezone' (host immediate)"
  else
    _fail "HA-INIT-02b: tz missing timedatectl call — host tz would stay UTC for several minutes"
  fi
fi

# HA-INIT-03: idempotency marker logic.
if [[ -f "$HA_INIT_SCRIPT" ]]; then
  grep -q 'ga-ha-init-applied' "$HA_INIT_SCRIPT" \
    && _pass "HA-INIT-03: ga-ha-init marker-guarded (idempotent across reboots)" \
    || _fail "HA-INIT-03: ga-ha-init missing marker guard — would re-run on every boot"
fi

# HA-INIT-04: unit ordering — after haos-supervisor (we hit its API).
if [[ -f "$HA_INIT_UNIT" ]]; then
  grep -q 'After=haos-supervisor.service' "$HA_INIT_UNIT" \
    && _pass "HA-INIT-04: ga-ha-init.service ordered After=haos-supervisor.service" \
    || _fail "HA-INIT-04: ga-ha-init.service missing After=haos-supervisor.service ordering"
fi

# HA-INIT-05: Restart=on-failure (handles slow first boot).
if [[ -f "$HA_INIT_UNIT" ]]; then
  grep -qE '^Restart=on-failure' "$HA_INIT_UNIT" \
    && _pass "HA-INIT-05: ga-ha-init.service has Restart=on-failure" \
    || _fail "HA-INIT-05: ga-ha-init.service missing Restart=on-failure"
fi

# HA-INIT-06: enabled at boot.
if [[ -L "${TARGET}/etc/systemd/system/multi-user.target.wants/ga-ha-init.service" ]]; then
  _pass "HA-INIT-06: ga-ha-init.service enabled (multi-user.target.wants symlink)"
else
  _fail "HA-INIT-06: ga-ha-init.service NOT enabled"
fi

# HA-INIT-07..09: late tz re-apply timer (beats Supervisor host.control
# revert at boot+~120s). ga-ha-init can't fork a sleeper — it's Type=oneshot
# KillMode=control-group, so a child dies when the main script exits.
# A dedicated timer in its own cgroup is the fix.
TZ_REAPPLY_SCRIPT="${TARGET}/usr/libexec/ga-ha-init-tz-reapply"
TZ_REAPPLY_SVC="${TARGET}/usr/lib/systemd/system/ga-ha-init-tz-reapply.service"
TZ_REAPPLY_TIMER="${TARGET}/usr/lib/systemd/system/ga-ha-init-tz-reapply.timer"

if [[ -x "$TZ_REAPPLY_SCRIPT" ]]; then
  _pass "HA-INIT-07: ga-ha-init-tz-reapply script present + executable"
else
  _fail "HA-INIT-07: ga-ha-init-tz-reapply script missing or not executable"
fi

# HA-INIT-08: timer fires AFTER Supervisor's host-sync (boot+~120s). We need
# OnBootSec strictly greater than that; assert >= 180s to be safe.
if [[ -f "$TZ_REAPPLY_TIMER" ]]; then
  ob=$(grep -oE 'OnBootSec=[0-9]+' "$TZ_REAPPLY_TIMER" | grep -oE '[0-9]+' | head -1)
  if [[ -n "$ob" && "$ob" -ge 180 ]]; then
    _pass "HA-INIT-08: tz-reapply timer OnBootSec=${ob}s (>=180s, past Supervisor host-sync)"
  else
    _fail "HA-INIT-08: tz-reapply timer OnBootSec=${ob:-unset} too early — Supervisor reverts at ~120s"
  fi
else
  _fail "HA-INIT-08: ga-ha-init-tz-reapply.timer unit missing"
fi

# HA-INIT-09: timer enabled at boot (timers.target.wants symlink) + service present.
if [[ -L "${TARGET}/etc/systemd/system/timers.target.wants/ga-ha-init-tz-reapply.timer" \
      && -f "$TZ_REAPPLY_SVC" ]]; then
  _pass "HA-INIT-09: tz-reapply timer enabled (timers.target.wants symlink) + service present"
else
  _fail "HA-INIT-09: tz-reapply timer NOT enabled or service unit missing"
fi

# =========================================================================
# EMMC-ERASE-01..05: eMMC first-boot wipe (= ga-flasher-py stage 35).
# Owned by ga-bootstrap-disk (NOT a separate ga-emmc-erase unit — that was
# deleted 2026-05-28 as a redundant duplicate; ga-bootstrap-disk does the
# wipe ~1s earlier with 3 guards vs the duplicate's 1). GAOS-05/06 cover the
# unit's existence+enablement; these tests cover the erase LOGIC, which had
# no build-test before (closing the WP-B gap).
# =========================================================================
EMMC_SCRIPT="${TARGET}/usr/libexec/ga-bootstrap-disk"

if [[ -x "$EMMC_SCRIPT" ]]; then
  _pass "EMMC-ERASE-01: ga-bootstrap-disk script present + executable"
else
  _fail "EMMC-ERASE-01: ga-bootstrap-disk script missing or not executable"
fi

# EMMC-ERASE-02: all THREE fail-closed guards present (the whole safety model).
#   A: iHost device-tree compatible   B: mmcblk0boot0 (proves eMMC, not SD)
#   C: root must be on mmcblk2 (SD) — never wipe the running system.
if [[ -f "$EMMC_SCRIPT" ]]; then
  _g=0
  grep -q 'itead,sonoff-ihost' "$EMMC_SCRIPT" && _g=$((_g+1))
  grep -q 'mmcblk0boot0' "$EMMC_SCRIPT" && _g=$((_g+1))
  grep -q 'mmcblk2' "$EMMC_SCRIPT" && _g=$((_g+1))
  if [[ "$_g" -eq 3 ]]; then
    _pass "EMMC-ERASE-02: ga-bootstrap-disk has all 3 erase guards (iHost + boot0 + root-on-SD)"
  else
    _fail "EMMC-ERASE-02: ga-bootstrap-disk missing erase guard(s) (found ${_g}/3) — could brick a device!"
  fi
fi

# EMMC-ERASE-03: idempotency marker (one wipe per device, ever).
if [[ -f "$EMMC_SCRIPT" ]]; then
  grep -q '.ga_emmc_erased' "$EMMC_SCRIPT" \
    && _pass "EMMC-ERASE-03: ga-bootstrap-disk marker-guarded (.ga_emmc_erased, one-shot)" \
    || _fail "EMMC-ERASE-03: ga-bootstrap-disk missing marker — would re-erase every boot"
fi

# EMMC-ERASE-04: wipe method — blkdiscard (fast TRIM) with a dd zero-fill fallback.
if [[ -f "$EMMC_SCRIPT" ]]; then
  if grep -q 'blkdiscard' "$EMMC_SCRIPT" && grep -qE 'dd if=/dev/zero' "$EMMC_SCRIPT"; then
    _pass "EMMC-ERASE-04: ga-bootstrap-disk wipes via blkdiscard + dd zero-fill fallback"
  else
    _fail "EMMC-ERASE-04: ga-bootstrap-disk missing blkdiscard or dd zero-fill fallback"
  fi
fi

# EMMC-ERASE-05: runs early, before Supervisor (sysinit.target.wants).
if [[ -L "${TARGET}/etc/systemd/system/sysinit.target.wants/ga-bootstrap-disk.service" ]]; then
  _pass "EMMC-ERASE-05: ga-bootstrap-disk.service enabled early (sysinit.target.wants symlink)"
else
  _fail "EMMC-ERASE-05: ga-bootstrap-disk.service NOT enabled in sysinit.target.wants"
fi

# =========================================================================
# GVU-01..03: the version URL the Supervisor polls, as BAKED into this rootfs.
# XVER-09 proves the recipe on the source; these read the artefact of a real
# bake. GA Supervisor >= 2025.11.5.6 reads /etc/ga-version-url (bind-mounted
# read-only by haos-supervisor) and falls back to main when it is absent.
# =========================================================================
echo ""
echo "--- Version URL (/etc/ga-version-url) ---"
GVU_FILE="${TARGET}/etc/ga-version-url"
GVU_MK="${HAOS_EXT_SRC}/package/hassio/hassio.mk"
GVU_DECLARED="$(sed -n 's/^HASSIO_VERSION_URL[[:space:]]*?\?=[[:space:]]*"\([^"]*\)".*/\1/p' "$GVU_MK" 2>/dev/null | head -1)"
# + the board's channel directory (Odoo #2176 B1b, board-channel-dir.sh via XVER-00)
[[ -n "$GVU_DECLARED" ]] && GVU_DECLARED="${GVU_DECLARED}${_rbt_chdir:-}"
if [[ -f "$GVU_FILE" ]]; then
  GVU_BAKED="$(cat "$GVU_FILE")"
  _pass "GVU-01: /etc/ga-version-url present in the rootfs: '$GVU_BAKED'"
  if [[ -z "$GVU_DECLARED" ]]; then
    _fail "GVU-02: cannot read HASSIO_VERSION_URL from $GVU_MK to compare with"
  elif [[ "$GVU_BAKED" == "$GVU_DECLARED" && "$(wc -l < "$GVU_FILE")" == 1 ]]; then
    _pass "GVU-02: /etc/ga-version-url equals hassio.mk HASSIO_VERSION_URL"
  else
    _fail "GVU-02: /etc/ga-version-url '$GVU_BAKED' != hassio.mk HASSIO_VERSION_URL '$GVU_DECLARED' (or not one line)"
  fi
  if [[ "$GVU_BAKED" == https://raw.githubusercontent.com/greenautarky/haos-version/*/ ]]; then
    _pass "GVU-03: /etc/ga-version-url is a greenautarky/haos-version base URL ending in '/'"
  else
    _fail "GVU-03: /etc/ga-version-url '$GVU_BAKED' is not https://raw.githubusercontent.com/greenautarky/haos-version/<branch>/"
  fi
else
  _fail "GVU-01: /etc/ga-version-url missing from the rootfs — the Supervisor would poll main whatever this image was baked from"
fi

# =========================================================================
# GA Release identifier — defense in depth around the BOSv1.2.21-rc2 bake1
# incident (2026-06-19). ga_build.sh's post-bake assert_ga_release_stamped
# also catches this; the test-suite-level check here protects against any
# future codepath that bypasses ga_build.sh.
# =========================================================================
echo ""
echo "--- GA Release identifier ---"

GA_REL_FILE="${TARGET}/etc/ga-release"
VERSION_YAML="${OUT}/../version.yaml"

# GA-REL-01: /etc/ga-release exists + non-empty
if [[ -s "$GA_REL_FILE" ]]; then
  GA_REL_STAMPED="$(cat "$GA_REL_FILE" | head -1 | tr -d '[:space:]')"
  _pass "GA-REL-01: /etc/ga-release present + non-empty: '$GA_REL_STAMPED'"
else
  _fail "GA-REL-01: /etc/ga-release missing or empty (post-bake stamping broke)"
  GA_REL_STAMPED=""
fi

# GA-REL-02: format matches BOSvMAJOR.MINOR.PATCH[-{rc,dev}N]
if [[ -n "$GA_REL_STAMPED" ]]; then
  if [[ "$GA_REL_STAMPED" =~ ^BOSv[0-9]+\.[0-9]+\.[0-9]+(-(rc|dev)[0-9]+)?$ ]]; then
    _pass "GA-REL-02: /etc/ga-release format matches BOSvMAJOR.MINOR.PATCH[-{rc,dev}N]"
  else
    _fail "GA-REL-02: /etc/ga-release format malformed: '$GA_REL_STAMPED'"
  fi
fi

# GA-REL-03: /etc/ga-release matches version.yaml's gaos_release (= what
# ga_build.sh's resolution should have produced). Catches the case where
# the source-of-truth diverged from the stamp (= the bake1 incident shape).
if [[ -n "$GA_REL_STAMPED" && -f "$VERSION_YAML" ]]; then
  GAOS_KEY="gaos_release"
  [[ "$_RBT_BOARD" == ihost ]] || GAOS_KEY="gaos_release_${_RBT_BOARD}"
  GAOS_YAML="$(sed -nE "s/^${GAOS_KEY}:[[:space:]]*\"?([^\"#[:space:]]+)\"?.*\$/\\1/p" \
               "$VERSION_YAML" 2>/dev/null | head -1)"
  if [[ -n "$GAOS_YAML" && "$GAOS_YAML" == "$GA_REL_STAMPED" ]]; then
    _pass "GA-REL-03: /etc/ga-release matches version.yaml gaos_release"
  elif [[ -z "$GAOS_YAML" ]]; then
    _skip "GA-REL-03: version.yaml gaos_release" "empty (env-var-only build path)"
  else
    _fail "GA-REL-03: /etc/ga-release '$GA_REL_STAMPED' != version.yaml '$GAOS_YAML' (= bake1 incident shape, rebake needed)"
  fi
else
  _skip "GA-REL-03: version.yaml comparison" "version.yaml not at ${VERSION_YAML}"
fi

# GA-REL-04: /etc/os-release also contains GA_RELEASE= line matching
OS_REL_FILE="${TARGET}/etc/os-release"
if [[ -n "$GA_REL_STAMPED" && -f "$OS_REL_FILE" ]]; then
  OS_REL_VAL="$(grep '^GA_RELEASE=' "$OS_REL_FILE" 2>/dev/null | sed -E 's/^GA_RELEASE="?([^"]*)"?$/\1/' | head -1)"
  if [[ "$OS_REL_VAL" == "$GA_REL_STAMPED" ]]; then
    _pass "GA-REL-04: /etc/os-release GA_RELEASE matches /etc/ga-release"
  else
    _fail "GA-REL-04: /etc/os-release GA_RELEASE='$OS_REL_VAL' differs from /etc/ga-release='$GA_REL_STAMPED'"
  fi
else
  _skip "GA-REL-04: os-release GA_RELEASE" "/etc/os-release not at ${OS_REL_FILE}"
fi

# =========================================================================
# Supervisor / Core channel + fork invariants (2026-06-23 audit)
#
# Guards the conclusions of the Core<->Supervisor fallback analysis:
# the OS must never let Supervisor drift to a DEV channel or pull the
# Supervisor fork from anywhere but greenautarky. The one real
# channel-drift vector is SUPERVISOR_DEV=1 forcing DEV on every boot
# (supervisor bootstrap.py); the image + feed are otherwise hardcoded
# to GA in usr/sbin/haos-supervisor.
# =========================================================================
echo "--- Supervisor channel + fork invariants ---"

SUPERVISOR_LAUNCH="${TARGET}/usr/sbin/haos-supervisor"

# SUP-CHANNEL-01: the supervisor launch script must NOT set SUPERVISOR_DEV.
# If it did, the supervisor bootstrap would force channel=DEV every boot
# -> the device fetches dev.json instead of stable.json.
if [[ -f "$SUPERVISOR_LAUNCH" ]]; then
  if grep -qE 'SUPERVISOR_DEV' "$SUPERVISOR_LAUNCH"; then
    _fail "SUP-CHANNEL-01: haos-supervisor references SUPERVISOR_DEV (= forces DEV channel every boot)"
  else
    _pass "SUP-CHANNEL-01: haos-supervisor does not set SUPERVISOR_DEV (channel stays stable)"
  fi
else
  _missing_in_image "SUP-CHANNEL-01" "SUPERVISOR_DEV guard -- ${SUPERVISOR_LAUNCH} missing, the Supervisor launcher is not in the image"
fi

# SUP-CHANNEL-02: the Supervisor image must be pulled from the GA fork.
if [[ -f "$SUPERVISOR_LAUNCH" ]]; then
  if _sup_image_is_ga "$SUPERVISOR_LAUNCH"; then
    _pass "SUP-CHANNEL-02: Supervisor image pinned to ghcr.io/greenautarky fork"
  else
    _fail "SUP-CHANNEL-02: Supervisor image is NOT pinned to ghcr.io/greenautarky (fork drift risk)"
  fi
else
  _missing_in_image "SUP-CHANNEL-02" "Supervisor image pin -- ${SUPERVISOR_LAUNCH} missing, the Supervisor launcher is not in the image"
fi

# SUP-CHANNEL-03: the bootstrap version-feed fallback in the launch
# script must point at the GA version feed, not upstream
# version.home-assistant.io.
if [[ -f "$SUPERVISOR_LAUNCH" ]]; then
  if grep -qE 'greenautarky/haos-version' "$SUPERVISOR_LAUNCH"; then
    # Code lines only: the 18.x launcher's header comment says, in words, that it
    # never asks version.home-assistant.io -- that sentence is not a reference.
    if grep -vE '^[[:space:]]*#' "$SUPERVISOR_LAUNCH" | grep -qE 'version\.home-assistant\.io/(stable|beta|dev)\.json'; then
      _fail "SUP-CHANNEL-03: launch script also references upstream version feed (fallback drift risk)"
    else
      _pass "SUP-CHANNEL-03: version-feed fallback uses greenautarky/haos-version only"
    fi
  else
    _skip "SUP-CHANNEL-03: version-feed fallback" "no feed URL in launch script (relies on supervisor const.py)"
  fi
else
  _missing_in_image "SUP-CHANNEL-03" "version-feed fallback -- ${SUPERVISOR_LAUNCH} missing, the Supervisor launcher is not in the image"
fi

# =========================================================================
# rc19 OS features — RAUC host-install bridge, telegraf per-device cred,
# every-boot vendored-component stager, push-ota --ga-release
# (2026-07-09 test-coverage add — self-contained block, rebase-friendly)
#
# These are static greps on the SHIPPED artifacts. They resolve each file to
# the built target tree when present, else the in-repo source (rootfs-overlay /
# buildroot-external/package / scripts), so the block also runs standalone
# against the repo tree WITHOUT a full build.
# =========================================================================
echo ""
echo "--- rc19 OS features (RAUC install bridge · telegraf cred · vendored stager · push-ota) ---"

# Source repo root: prefer in-build $SRC, else derive from the script location.
GA_SRC=""
if [[ -n "${SRC:-}" && -d "${SRC}/buildroot-external" ]]; then
  GA_SRC="$SRC"
elif [[ -d "$(dirname "$0")/../../buildroot-external" ]]; then
  GA_SRC="$(cd "$(dirname "$0")/../.." && pwd)"
fi
OVL="${GA_SRC:+${GA_SRC}/buildroot-external/rootfs-overlay}"
PKG_TG="${GA_SRC:+${GA_SRC}/buildroot-external/package/telegraf}"

# --- RAUC host-install bridge (ga-rauc-install + .path unit) ---
RAUC_INSTALL="${TARGET}/usr/sbin/ga-rauc-install"
[[ -f "$RAUC_INSTALL" ]] || RAUC_INSTALL="${OVL}/usr/sbin/ga-rauc-install"

# --- Volatile journal + bounded failure trail (Odoo #1256, option C) ---
# Source-level counterpart of tests/gates/journald_volatile/selftest.sh (which
# runs over fixtures and the live script); this block checks the BUILT tree.
# HAOS 18.x: upstream owns etc/systemd/journald.conf (Storage=auto); the GA
# value comes from a journald.conf.d drop-in and a board drop-in sorts after
# it, so the values are the EFFECTIVE ones over main file + all drop-ins
# (scripts/lib/journald-effective.sh), never one file's.
# shellcheck source=../../scripts/lib/journald-effective.sh
. "${_RBT_ROOT}/scripts/lib/journald-effective.sh"
_jd_roots=("${TARGET}")
# A populated build has ga-boot-check; a bare/partial target dir must not
# mask a missing file by silently testing the source instead. The source view
# is this board's overlays in its defconfig order.
if [[ ! -f "${TARGET}/usr/libexec/ga-boot-check" ]]; then
  mapfile -t _jd_roots < <(GA_REPO_ROOT="${_RBT_ROOT}" ga_overlay_roots "$_RBT_BOARD")
fi
_jd_f() { ov_file "$1" "${_jd_roots[@]}" 2>/dev/null || echo "/nonexistent/$1"; }
if [[ "${#_jd_roots[@]}" -gt 0 ]] && jd_files "${_jd_roots[@]}" >/dev/null 2>&1; then
  _jd_st="$(jd_effective Storage "${_jd_roots[@]}")"
  [[ "$_jd_st" == "volatile" ]] \
    && _pass "JD-B01: journald's effective Storage= is volatile ($(jd_files "${_jd_roots[@]}" | wc -l) files)" \
    || _fail "JD-B01: journald's effective Storage= is '${_jd_st}', not volatile (journald is the largest SD writer when persistent)"
  [[ "$(jd_effective RuntimeMaxUse "${_jd_roots[@]}")" =~ ^[0-9]+M$ ]] \
    && _pass "JD-B02: the RAM journal is bounded (effective RuntimeMaxUse)" \
    || _fail "JD-B02: effective RuntimeMaxUse missing - the RAM journal is unbounded"
  if [[ -x "$(_jd_f usr/libexec/ga-journal-dump)" ]]; then
    _pass "JD-B03: ga-journal-dump present and executable"
    grep -qE '^MAX_BYTES=2097152$' "$(_jd_f usr/libexec/ga-journal-dump)" \
      && _pass "JD-B04: dump bound is 2 MiB" || _fail "JD-B04: MAX_BYTES is not 2097152"
  else
    _fail "JD-B03: ga-journal-dump missing or not executable"
  fi
  { grep -q 'ExecStop=/usr/libexec/ga-journal-dump' "$(_jd_f usr/lib/systemd/system/ga-journal-dump-shutdown.service)" 2>/dev/null \
    && [[ -L "$(_jd_f etc/systemd/system/sysinit.target.wants/ga-journal-dump-shutdown.service)" ]]; } \
    && _pass "JD-B05: shutdown dump unit runs the script on stop and is enabled" \
    || _fail "JD-B05: shutdown dump unit missing, without ExecStop, or not enabled"
  grep -q 'ga-journal-dump' "$(_jd_f usr/sbin/ga-rauc-install)" 2>/dev/null \
    && _pass "JD-B06: ga-rauc-install dumps before the install" || _fail "JD-B06: ga-rauc-install does not call ga-journal-dump"
  grep -q 'ga-journal-dump' "$(_jd_f usr/libexec/ga-boot-check)" 2>/dev/null \
    && _pass "JD-B07: ga-boot-check dumps on an unclean previous boot" || _fail "JD-B07: ga-boot-check does not call ga-journal-dump"
  # --- host/kernel trail (Odoo #2230 option c1): source-level twin of tests/gates/journal_trail ---
  _jt="$(_jd_f usr/libexec/ga-journal-trail)"
  { [[ -x "$_jt" ]] && grep -qE '^MAX_FILE=524288$' "$_jt" && grep -qE '^KEEP=2$' "$_jt" && grep -qE '^MAX_APPEND=65536$' "$_jt"; } \
    && _pass "JD-B08: ga-journal-trail present, executable, bounded (2 x 512 KiB, 64 KiB per flush)" \
    || _fail "JD-B08: ga-journal-trail missing, not executable, or its bounds changed"
  { grep -qE '^ExecStart=/usr/libexec/ga-journal-trail( |$)' "$(_jd_f usr/lib/systemd/system/ga-journal-trail.service)" 2>/dev/null \
    && grep -qE '^LogLevelMax=notice$' "$(_jd_f usr/lib/systemd/system/ga-journal-trail.service)" 2>/dev/null \
    && grep -qE '^OnUnitActiveSec=120$' "$(_jd_f usr/lib/systemd/system/ga-journal-trail.timer)" 2>/dev/null \
    && ! grep -qiE '^Persistent=(true|yes|1|on)' "$(_jd_f usr/lib/systemd/system/ga-journal-trail.timer)" 2>/dev/null \
    && [[ -L "$(_jd_f etc/systemd/system/timers.target.wants/ga-journal-trail.timer)" ]]; } \
    && _pass "JD-B09: trail service (LogLevelMax=notice) + 2-min timer (no Persistent=) enabled" \
    || _fail "JD-B09: trail service/timer missing, uncapped, persistent, or not enabled"
  { [[ -x "$(_jd_f usr/libexec/ga-journal-trail-migrate)" ]] \
    && grep -q 'import-journal' "$(_jd_f usr/libexec/ga-journal-trail-migrate)" \
    && [[ -L "$(_jd_f etc/systemd/system/multi-user.target.wants/ga-journal-trail-migrate.service)" ]] \
    && grep -q 'ExecStop=-/usr/libexec/ga-journal-trail shutdown' "$(_jd_f usr/lib/systemd/system/ga-journal-dump-shutdown.service)" 2>/dev/null; } \
    && _pass "JD-B10: legacy-journal migration enabled; shutdown flush wired" \
    || _fail "JD-B10: migration script/unit missing or not enabled, or the shutdown flush is not wired"
  { grep -qE '^[^#]*echo "<4>BOOT VERDICT: clean' "$(_jd_f usr/libexec/ga-boot-check)" 2>/dev/null \
    && grep -qE '^[^#]*echo "<4>\[ga-rauc-install\] REBOOT REASON' "$(_jd_f usr/sbin/ga-rauc-install)" 2>/dev/null \
    && grep -qE '^[^#]*log warning "SWITCH seq=' "$(_jd_f usr/sbin/ga-uplink-ladder)" 2>/dev/null; } \
    && _pass "JD-B11: boot verdict, RAUC reboot reason and uplink switch are emitted at warning (the trail keeps priority <= warning)" \
    || _fail "JD-B11: a host event the trail depends on (boot verdict / reboot reason / uplink switch) is not at warning level"
else
  _fail "JD-B01..07: no journald.conf in ${TARGET} or the ${_RBT_BOARD} overlays (${_jd_roots[*]:-none resolved})"
fi

if [[ -f "$RAUC_INSTALL" ]]; then
  _pass "RAUC-01: ga-rauc-install helper present"

  # RAUC-02: reads the per-rc ga_release sidecar (<request>.rc, head -c 64).
  if grep -qF 'REQUEST_RC_FILE="${REQUEST_FILE}.rc"' "$RAUC_INSTALL" 2>/dev/null \
     && grep -qF 'head -c 64 "$REQUEST_RC_FILE"' "$RAUC_INSTALL" 2>/dev/null; then
    _pass "RAUC-02: reads the per-rc ga_release sidecar (<request>.rc)"
  else
    _fail "RAUC-02: sidecar read missing (REQUEST_RC_FILE / head -c 64)"
  fi

  # RAUC-03: per-rc slot URL includes the ga_release label.
  if grep -qF 'PRIMARY_URL="${BASE_URL}/${GA_RELEASE}/haos_${BOARD}-' "$RAUC_INSTALL" 2>/dev/null; then
    _pass "RAUC-03: per-rc slot URL built from \${GA_RELEASE}"
  else
    _fail "RAUC-03: per-rc PRIMARY_URL construction missing"
  fi

  # RAUC-04: prod fallback (version-only slot) on per-rc slot miss.
  if grep -qF 'FALLBACK_URL="${BASE_URL}/haos_${BOARD}-' "$RAUC_INSTALL" 2>/dev/null \
     && grep -q 'falling back' "$RAUC_INSTALL" 2>/dev/null; then
    _pass "RAUC-04: prod fallback to version-only slot on per-rc miss"
  else
    _fail "RAUC-04: prod fallback (FALLBACK_URL) missing"
  fi
else
  _skip "RAUC-01: ga-rauc-install helper" "not at target or overlay"
  _skip "RAUC-02: sidecar read" "ga-rauc-install absent"
  _skip "RAUC-03: per-rc slot URL" "ga-rauc-install absent"
  _skip "RAUC-04: prod fallback" "ga-rauc-install absent"
fi

# RAUC-05: the .path watcher unit exists + watches the request file + wanted.
RAUC_PATH="${TARGET}/usr/lib/systemd/system/ga-rauc-install.path"
[[ -f "$RAUC_PATH" ]] || RAUC_PATH="${OVL}/usr/lib/systemd/system/ga-rauc-install.path"
if [[ -f "$RAUC_PATH" ]] \
   && grep -qx 'PathChanged=/mnt/data/supervisor/addons/data/99f1cad4_ga_manager/ga-rauc-install-request' "$RAUC_PATH" 2>/dev/null \
   && grep -qx 'PathChanged=/mnt/data/supervisor/apps/data/99f1cad4_ga_manager/ga-rauc-install-request' "$RAUC_PATH" 2>/dev/null \
   && grep -q 'WantedBy=multi-user.target' "$RAUC_PATH" 2>/dev/null; then
  _pass "RAUC-05: ga-rauc-install.path watches the request file in ga_manager's pinned data dir, not /share (ADR-0041)"
else
  _fail "RAUC-05: ga-rauc-install.path unit missing or not wired to the request file"
fi

# RAUC-06: the .path unit is enabled (checked-in wants symlink).
RAUC_LINK="${TARGET}/usr/lib/systemd/system/multi-user.target.wants/ga-rauc-install.path"
[[ -L "$RAUC_LINK" || -f "$RAUC_LINK" ]] || RAUC_LINK="${OVL}/usr/lib/systemd/system/multi-user.target.wants/ga-rauc-install.path"
[[ -L "$RAUC_LINK" || -f "$RAUC_LINK" ]] \
  && _pass "RAUC-06: ga-rauc-install.path enabled (multi-user.target.wants symlink)" \
  || _fail "RAUC-06: ga-rauc-install.path NOT enabled (no wants symlink)"

# --- telegraf.service per-device InfluxDB cred, SERVICE side (extends CFG-28/CFG-31) ---
TG_ENV_SRC="${TARGET}/usr/libexec/ga-telegraf-env"
[[ -f "$TG_ENV_SRC" ]] || TG_ENV_SRC="${PKG_TG}/ga-telegraf-env"
if [[ -f "$TG_ENV_SRC" ]]; then
  # TGSVC-01: bounded wait for the /share cred file (6x5s) — never block forever.
  if grep -qE 'while \[ "\$n" -le 6 \]|for n in 1 2 3 4 5 6' "$TG_ENV_SRC" 2>/dev/null \
     && grep -qF 'ga-fleet-influx.yaml' "$TG_ENV_SRC" 2>/dev/null; then
    _pass "TGSVC-01: ga-telegraf-env has the bounded cred wait (6x5s)"
  else
    _fail "TGSVC-01: ga-telegraf-env bounded cred wait missing"
  fi
  # TGSVC-02: fail-safe — a missing cred must NOT fail the unit (exit 0), else a
  # cred-delivery lag would take telegraf down.
  if grep -qE 'writes will 401|without one' "$TG_ENV_SRC" 2>/dev/null \
     && grep -q 'exit 0' "$TG_ENV_SRC" 2>/dev/null; then
    _pass "TGSVC-02: cred wait is fail-safe (missing cred -> no auth, exit 0)"
  else
    _fail "TGSVC-02: ga-telegraf-env cred wait not fail-safe (could block/kill the unit)"
  fi
  # TGSVC-03 (NEW, Odoo #519): the env must be REWRITTEN in full every start —
  # an append-only builder made the empty INFLUX_USER permanent. A truncating
  # redirect (> "$ENV_FILE") is the guarantee that a wrong value can heal.
  if grep -qE '>[[:space:]]*"\$ENV_FILE"' "$TG_ENV_SRC" 2>/dev/null; then
    _pass "TGSVC-03: env file is rewritten in full every start (wrong values can heal)"
  else
    _fail "TGSVC-03: env file is only appended to — a bad value would be permanent"
  fi
else
  _skip "TGSVC-01: bounded cred wait" "ga-telegraf-env not found"
  _skip "TGSVC-02: fail-safe cred wait" "ga-telegraf-env not found"
  _skip "TGSVC-03: env rewritten in full" "ga-telegraf-env not found"
fi

# TGSVC-03: telegraf.conf keeps the ${INFLUX_PASSWORD} placeholder (companion to
# CFG-31; resolved via the source-fallback so it also runs standalone).
TG_CONF_SRC="${TARGET}/etc/telegraf/telegraf.conf"
[[ -f "$TG_CONF_SRC" ]] || TG_CONF_SRC="${PKG_TG}/telegraf.conf"
if grep -qF 'password = "${INFLUX_PASSWORD}"' "$TG_CONF_SRC" 2>/dev/null; then
  _pass "TGSVC-03: telegraf.conf keeps the \${INFLUX_PASSWORD} placeholder (runtime-substituted)"
else
  _fail "TGSVC-03: telegraf.conf \${INFLUX_PASSWORD} placeholder missing/replaced"
fi

# --- every-boot vendored-component stager (ga-stage-vendored-components) ---
STAGE_SVC="${TARGET}/usr/lib/systemd/system/ga-stage-vendored-components.service"
[[ -f "$STAGE_SVC" ]] || STAGE_SVC="${OVL}/usr/lib/systemd/system/ga-stage-vendored-components.service"
if [[ -f "$STAGE_SVC" ]] \
   && grep -q 'ExecStart=/usr/libexec/ga-stage-vendored-components' "$STAGE_SVC" 2>/dev/null \
   && grep -q 'Type=oneshot' "$STAGE_SVC" 2>/dev/null; then
  _pass "STAGE-01: ga-stage-vendored-components.service present (oneshot -> libexec)"
else
  _fail "STAGE-01: ga-stage-vendored-components.service missing or not wired to the stager"
fi

STAGE_BIN="${TARGET}/usr/libexec/ga-stage-vendored-components"
[[ -f "$STAGE_BIN" ]] || STAGE_BIN="${OVL}/usr/libexec/ga-stage-vendored-components"
[[ -f "$STAGE_BIN" ]] \
  && _pass "STAGE-02: ga-stage-vendored-components stager script present" \
  || _fail "STAGE-02: ga-stage-vendored-components stager script missing"

# STAGE-03: enabled every boot (sysinit.target.wants symlink).
STAGE_LINK="${TARGET}/etc/systemd/system/sysinit.target.wants/ga-stage-vendored-components.service"
[[ -L "$STAGE_LINK" || -f "$STAGE_LINK" ]] || STAGE_LINK="${OVL}/etc/systemd/system/sysinit.target.wants/ga-stage-vendored-components.service"
[[ -L "$STAGE_LINK" || -f "$STAGE_LINK" ]] \
  && _pass "STAGE-03: stager enabled every boot (sysinit.target.wants symlink)" \
  || _fail "STAGE-03: stager NOT enabled (no sysinit.target.wants symlink)"

# STAGE-04: source and both destinations are the expected paths.
#
# The defaults are now written as ${GA_STAGE_*:-...} so the host suite can
# point the stager at a temp tree. Matching on the DEFAULT rather than the bare
# assignment keeps this test about the shipped paths and not about the syntax.
if [[ -f "$STAGE_BIN" ]] \
   && grep -qF 'GA_STAGE_SRC:-/usr/share/ga/custom_components' "$STAGE_BIN" 2>/dev/null \
   && grep -qF 'GA_STAGE_SHARE_DST:-/mnt/data/supervisor/share/ga-custom-components' "$STAGE_BIN" 2>/dev/null; then
  _pass "STAGE-04: stages /usr/share/ga -> /share/ga-custom-components (compat bridge)"
else
  _fail "STAGE-04: stager SRC/compat-DST paths not as expected"
fi

# STAGE-05: the TRUSTED destination exists — this is the security property.
#
# The staged tree is a CODE path: the ga_manager placer copies it into
# /config/custom_components/ and Core imports every enabled component from
# there. /share is writable by every add-on declaring `share:rw`, and the
# manifest version-gate is a CHANGE gate, not a TRUST gate (the writer owns
# both sides of the comparison). So the components must also be staged into the
# add-on-private data dir, which the placer prefers from ga_manager 0.105.0.
#
# Pinned separately from STAGE-04 so that dropping the trusted destination and
# keeping the compat one — which would look like a tidy-up — fails loudly.
if [[ -f "$STAGE_BIN" ]] \
   && grep -qE '^[[:space:]]*if \[ -n "\$\{GA_STAGE_PRIV_GLOB:-\}" \]; then$' "$STAGE_BIN" 2>/dev/null \
   && grep -qE '^[[:space:]]*PRIV_PARENT_GLOB="\$GA_STAGE_PRIV_GLOB"$' "$STAGE_BIN" 2>/dev/null \
   && grep -qE '^[[:space:]]*\. "\$\{GA_DATA_ROOT_LIB:-/usr/libexec/ga-data-root.sh\}"$' "$STAGE_BIN" 2>/dev/null \
   && grep -qE '^[[:space:]]*PRIV_PARENT_GLOB="\$\(ga_data_root_or_unresolved\)/\*_ga_manager"$' "$STAGE_BIN" 2>/dev/null \
   && ! grep -v '^[[:space:]]*#' "$STAGE_BIN" 2>/dev/null | grep -qE 'supervisor/(addons|apps)' \
   && grep -qE 'stage_tree "\$priv_parent/ga-custom-components"' "$STAGE_BIN" 2>/dev/null; then
  _pass "STAGE-05: also stages into the add-on-private dir (not add-on-writable)"
else
  _fail "STAGE-05: trusted (add-on-private) staging destination missing — /share would be the only source and it is add-on-writable"
fi

# STAGE-06: the compat copy must not be the ONLY thing a reader can rely on.
# A stager that silently skips the trusted destination when the add-on data dir
# is absent is correct (the add-on is not installed yet); one that skips it
# without saying so is not, because the next boot's log is the only evidence.
if [[ -f "$STAGE_BIN" ]] \
   && grep -qF 'trusted staging skipped this boot' "$STAGE_BIN" 2>/dev/null; then
  _pass "STAGE-06: a skipped trusted staging is logged, not silent"
else
  _fail "STAGE-06: stager can skip trusted staging without logging it"
fi

# --- push-ota.sh --ga-release path ---
PUSH_OTA="${GA_SRC:+${GA_SRC}/scripts/push-ota.sh}"
if [[ -n "$PUSH_OTA" && -f "$PUSH_OTA" ]]; then
  # POTA-01: the script parses cleanly.
  bash -n "$PUSH_OTA" 2>/dev/null \
    && _pass "POTA-01: push-ota.sh parses (bash -n)" \
    || _fail "POTA-01: push-ota.sh has a syntax error (bash -n)"

  # POTA-02: --ga-release is parsed AND validated against the [A-Za-z0-9.-] charset.
  if grep -qF -- '--ga-release) GA_RELEASE=' "$PUSH_OTA" 2>/dev/null \
     && grep -qF '*[!A-Za-z0-9.-]*' "$PUSH_OTA" 2>/dev/null; then
    _pass "POTA-02: --ga-release parsed + charset-validated"
  else
    _fail "POTA-02: --ga-release parse/validation missing"
  fi
else
  _skip "POTA-01: push-ota.sh parses" "scripts/push-ota.sh not found (source tree only)"
  _skip "POTA-02: --ga-release validation" "scripts/push-ota.sh not found (source tree only)"
fi

# =========================================================================
# Root password — fail-closed: no image may ship passwordless root. One build
# mode since ADR-0027 D9, so there is no "non-prod" image this may pass on.
# =========================================================================
_shadow="$TARGET/etc/shadow"
if [ -f "$_shadow" ]; then
  _rootpw=$(awk -F: '$1=="root"{print $2}' "$_shadow")
  case "$_rootpw" in
    '$6$'*) _pass "ROOTPW-01: image ships a SHA-512 root password hash" ;;
    '')     _fail "ROOTPW-01: image ships EMPTY (passwordless) root — set ROOT_PW_HASH" ;;
    *)      _fail "ROOTPW-01: root password is not a \$6\$ hash ('${_rootpw}')" ;;
  esac
else
  _skip "ROOTPW-01: root password fail-closed" "no ${_shadow} (source tree only)"
fi

# =========================================================================
# Retired RAUC CA bridge — must be GONE (operator decision 2026-07-30)
# =========================================================================
# RAUC-LEGACY-01/02 used to exercise the gate both ways: the retired pre-2026-03-27
# CA had to be baked ONLY when GA_LEGACY_CA_BRIDGE=true. Good tests for a gated
# bridge — but the bridge itself was the liability. That cert is a self-signed
# CA:TRUE root valid to 2035, system.conf has no check-crl, so trusting it
# fleet-wide had no revocation path and un-did the key rotation.
#
# Hard cut: the flag, the cert and add_legacy_ca_if_enabled() are deleted. A test
# that exercises a gate is now the wrong shape — the property to assert is
# ABSENCE, and re-adding the bridge must have to delete a check rather than flip
# a value.
# GA_SRC_ROOT first, for the same reason as the SRC block above: hardcoding
# /build here made this check unreachable by failure injection.
_lca_src="${GA_SRC_ROOT:-/build}"
[[ -d "${_lca_src}/buildroot-external" ]] || _lca_src="$(cd "$(dirname "$0")/../.." && pwd)"
_lca_residue=""
[[ -f "${_lca_src}/buildroot-external/ota/legacy-signing-cert.pem" ]] && _lca_residue+="ota/legacy-signing-cert.pem "
grep -q '^GA_LEGACY_CA_BRIDGE=' "${HAOS_EXT_SRC}/meta" 2>/dev/null && _lca_residue+="GA_LEGACY_CA_BRIDGE-in-meta "
grep -q 'function add_legacy_ca_if_enabled' "${HAOS_EXT_SRC}/scripts/rauc.sh" 2>/dev/null && _lca_residue+="add_legacy_ca_if_enabled() "
if [[ -z "$_lca_residue" ]]; then
  _pass "SRC-21: retired CA bridge fully removed (no cert, no flag, no bake function)"
else
  _fail "SRC-21: retired CA bridge RESIDUE: ${_lca_residue}— one line from re-trusting a CA with no revocation path, fleet-wide"
fi

# =========================================================================
# SRC-23: the image must FILL both RAUC slot pairs, not just allocate them
# =========================================================================
# Measured on K31 on 2026-08-18: an SD flash left kernel1/system1 empty, so RAUC
# reported the inactive slot as installed_version=null / bootable=false and
# rollback.possible=false. A brand-new device therefore had NO rollback target,
# and the first OTA it ever received was un-rollback-able by construction — the
# one you most want to be able to undo.
#
# Source-level on purpose: this is the layout DECLARATION. Whether the bytes
# actually landed is asserted on the device by PROV-11 (provisioning/test.sh),
# because only a flashed device can answer that. Two layers, two questions.
_slot1_missing=""
for _pcfg in "${HAOS_EXT_SRC}/genimage/partitions-os-gpt.cfg" \
             "${HAOS_EXT_SRC}/genimage/partitions-os-mbr.cfg"; do
  [[ -f "$_pcfg" ]] || { _slot1_missing+="$(basename "$_pcfg"):absent "; continue; }
  for _part in hassos-kernel1 hassos-system1; do
    # the partition block, then whether it declares an image
    if ! awk -v p="partition ${_part} {" '
           index($0, p) { inblock=1 }
           inblock && /^[[:space:]]*image[[:space:]]*=/ { found=1 }
           inblock && /^}/ { exit }
           END { exit !found }' "$_pcfg"; then
      _slot1_missing+="$(basename "$_pcfg"):${_part} "
    fi
  done
done
if [[ -z "$_slot1_missing" ]]; then
  _pass "SRC-23: both layouts fill hassos-kernel1 + hassos-system1 (a flashed device has a rollback target)"
else
  _fail "SRC-23: slot-1 partitions ALLOCATED BUT EMPTY: ${_slot1_missing}— a fresh device would have no rollback target, and its first OTA would be un-rollback-able"
fi

# =========================================================================
# SRC-BC-01: the build container is reproducible (Odoo #1288)
# =========================================================================
# Debian 11's LTS ended 2026-08-31: the live mirror listed packages that 404, so
# an unpinned `apt-get install` could no longer build the container and the only
# copy was one cached image on the builder. The Dockerfile therefore pins the
# base image by digest, apt to an exact snapshot.debian.org timestamp, and
# docker-ce / docker-ce-cli / containerd.io by version + SHA-256. The checker is
# scripts/check-build-container.sh (self-tested in CI, tests/gates/build_container).
_bc_gate="${SRC}/scripts/check-build-container.sh"
if [[ -f "${SRC}/Dockerfile" && -x "$_bc_gate" ]]; then
  if _bc_out="$("$_bc_gate" "${SRC}/Dockerfile" 2>&1)"; then
    _pass "SRC-BC-01: build container pinned (base digest, exact apt snapshot, docker debs by version+sha256)"
  else
    _fail "SRC-BC-01: ${_bc_out}"
  fi
else
  _skip "SRC-BC-01: build container pinned" "no Dockerfile / checker in the source root"
fi

# =========================================================================
# RAUC keyring CONTENTS — what actually shipped, not what rauc.sh intended
# =========================================================================
# Runs the audit over ${TARGET}/etc/rauc/keyring.pem. The audit compares every
# certificate, by SHA-256 fingerprint, against the ONE OTA root pinned as a
# constant in the audit itself (ADR-0027 D9) — never against the build inputs,
# and never against a mode the caller or the image claims. There is no mode:
# before D9 the expected anchor depended on GA_ENV, and a check whose verdict
# depends on who ran it was red on good images and silenceable by a variable.
# It is the only check that notices an extra certificate in the shipped trust
# set. [Odoo #624]
_kr_script="${SRC:-}/scripts/verify-rauc-keyring.sh"

if [[ -x "$_kr_script" && -f "${TARGET}/etc/rauc/keyring.pem" ]]; then
  _kr_out="$(REPO_ROOT="${SRC}" "$_kr_script" "$OUT" 2>&1)"
  _kr_rc=$?
  case "$_kr_rc" in
    0) _pass "RAUC-KEYRING-01: shipped keyring holds exactly the pinned OTA root" ;;
    2) _fail "RAUC-KEYRING-01: keyring audit could not run (exit 2) — trust set UNVERIFIED$(printf '\n%s' "$_kr_out" | sed 's/^/      /')" ;;
    *) _fail "RAUC-KEYRING-01: keyring audit found trust-anchor problem(s)$(printf '\n%s' "$_kr_out" | sed 's/^/      /')" ;;
  esac
elif [[ ! -x "$_kr_script" ]]; then
  _fail "RAUC-KEYRING-01: scripts/verify-rauc-keyring.sh missing/not executable"
else
  _skip "RAUC-KEYRING-01: shipped keyring contents" "no ${TARGET}/etc/rauc/keyring.pem (source tree only)"
fi

# =========================================================================
# Package source pinning — mutable tags -> immutable SHAs / hashes (Vuln-11)
# =========================================================================
_nb_mk="${SRC:-}/buildroot-external/package/netbird/netbird.mk"
if [[ -n "${SRC:-}" && -f "$_nb_mk" ]]; then
  if grep -qE '^NETBIRD_VERSION[[:space:]]*=[[:space:]]*[0-9a-f]{40}[[:space:]]*$' "$_nb_mk" \
     && ! grep -qE '^NETBIRD_VERSION[[:space:]]*=.*refs/tags/' "$_nb_mk"; then
    _pass "SRC-PIN-01: netbird pinned to an immutable commit SHA (not a mutable tag)"
  else
    _fail "SRC-PIN-01: netbird NOT pinned to a commit SHA — a moved tag can swap the source (Vuln-11)"
  fi
else
  _skip "SRC-PIN-01: netbird commit-SHA pin" "netbird.mk not found (no source tree)"
fi
_tg_hash="${SRC:-}/buildroot-external/package/telegraf/telegraf.hash"
if [[ -n "${SRC:-}" && -f "$_tg_hash" ]]; then
  grep -qE '^sha256[[:space:]]+[0-9a-f]{64}[[:space:]]+v[0-9.]+\.tar\.gz' "$_tg_hash" \
    && _pass "SRC-PIN-02: telegraf source archive has a sha256 hash (pins the tag)" \
    || _fail "SRC-PIN-02: telegraf.hash missing a source-archive sha256 (Vuln-11)"
else
  _skip "SRC-PIN-02: telegraf source hash" "telegraf.hash not found (no source tree)"
fi

# SRC-PIN-03: the netbird SHA pin and NETBIRD_TAG must agree. Pinning the SHA
# (Vuln-11) broke the ga_build.sh pre-flight, which parsed the old refs/tags
# form — every bake failed on it and NOTHING caught that until the rc36 train
# (2026-07-28), because package pins were bake-verified only. This asserts the
# same invariant at source level, so CI catches a drifting pair without a bake.
_nb_mk="${SRC:-}/buildroot-external/package/netbird/netbird.mk"
_nb_sh="${SRC:-}/scripts/ga_build.sh"
if [[ -n "${SRC:-}" && -f "$_nb_mk" && -f "$_nb_sh" ]]; then
  _nb_mk_tag=$(grep '^NETBIRD_UPSTREAM_TAG' "$_nb_mk" | sed 's/.*=[[:space:]]*v\?//' | tr -d '[:space:]')
  _nb_sh_tag=$(grep -oE 'NETBIRD_TAG="\$\{NETBIRD_TAG:-v?[0-9.]+\}"' "$_nb_sh" \
    | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1)
  if [[ -z "$_nb_mk_tag" ]]; then
    _fail "SRC-PIN-03: netbird.mk has no NETBIRD_UPSTREAM_TAG (pre-flight cannot verify the SHA pin)"
  elif [[ "$_nb_mk_tag" == "$_nb_sh_tag" ]]; then
    _pass "SRC-PIN-03: netbird SHA pin and NETBIRD_TAG agree ($_nb_mk_tag)"
  else
    _fail "SRC-PIN-03: netbird tag drift — ga_build.sh=$_nb_sh_tag but netbird.mk=$_nb_mk_tag"
  fi
else
  _skip "SRC-PIN-03: netbird tag/SHA agreement" "no source tree"
fi

# =========================================================================
# CVE scan coverage — an empty report must never pass as a clean one
#
# Until 2026-07-28 the OS scan reported "CLEAN: no CRITICAL/HIGH" on every
# build while evaluating 0 of 208 packages: trivy detects `family="buildroot"`,
# declares it unsupported, and returns success. The empty report then shipped
# in the release bundle as CVE evidence. These tests pin the fail-closed
# behaviour that replaced it. See KB #172.
# =========================================================================
_cve_src="/build"
[[ -d "${_cve_src}/scripts" ]] || _cve_src="$(cd "$(dirname "$0")/../.." && pwd)"
_cve_sh="${_cve_src}/scripts/scan-cves.sh"
if [[ -f "$_cve_sh" ]]; then
  # CVE-SCAN-01: the coverage assertion exists and is wired to the fatal exit
  if grep -q 'list-all-pkgs' "$_cve_sh" \
     && grep -qE 'COVERAGE_MIN_PCT' "$_cve_sh" \
     && grep -q 'SCAN_BROKEN=true' "$_cve_sh" \
     && grep -qE '^[[:space:]]*exit 2$' "$_cve_sh"; then
    _pass "CVE-SCAN-01: OS scan verifies coverage and exits 2 when it evaluated nothing"
  else
    _fail "CVE-SCAN-01: coverage assertion missing — a 0-package scan could pass as clean again"
  fi

  # CVE-SCAN-02: the known no-op signatures are detected, not ignored
  if grep -q 'Unsupported os' "$_cve_sh" && grep -q 'No OS package is detected' "$_cve_sh"; then
    _pass "CVE-SCAN-02: scanner no-op signatures ('Unsupported os') are treated as failure"
  else
    _fail "CVE-SCAN-02: no-op signature detection missing from scan-cves.sh"
  fi

  # CVE-SCAN-03: live decision logic. Drives scan-cves.sh with a stub scanner
  # that reproduces the exact real-world no-op (logs "Unsupported os", writes an
  # empty result set, exits 0) and asserts the script refuses to call that clean.
  # Hermetic on purpose — needs no build output and no real trivy, so the
  # regression guard also runs on-device and in plain CI.
  if command -v jq >/dev/null 2>&1; then
    _cve_tmp=$(mktemp -d)
    mkdir -p "${_cve_tmp}/bin"
    cat > "${_cve_tmp}/bin/trivy" <<'CVEEOF'
#!/usr/bin/env bash
# stub: reproduces trivy's silent no-op on a Buildroot CycloneDX SBOM
_out=""; while [[ $# -gt 0 ]]; do [[ "$1" == "--output" ]] && _out="$2"; shift; done
echo 'WARN  No OS package is detected.' >&2
echo 'WARN  Unsupported os  family="buildroot"' >&2
[[ -n "$_out" ]] && echo '{"Results":[]}' > "$_out"
exit 0
CVEEOF
    chmod +x "${_cve_tmp}/bin/trivy"
    cat > "${_cve_tmp}/sbom.json" <<'CVEEOF'
{"bomFormat":"CycloneDX","specVersion":"1.6","version":1,
 "metadata":{"component":{"type":"operating-system","name":"ga-os-test"}},
 "components":[{"type":"library","name":"alpha","version":"1.0"},
               {"type":"library","name":"beta","version":"2.0"}]}
CVEEOF
    set +e
    PATH="${_cve_tmp}/bin:$PATH" GA_SBOM="${_cve_tmp}/sbom.json" \
      OUTPUT_DIR="${_cve_tmp}/out" ALLOW_FILE="${_cve_tmp}/none" \
      "$_cve_sh" --sbom >"${_cve_tmp}/log" 2>&1
    _cve_rc=$?
    set -e
    if [[ "$_cve_rc" -eq 2 ]]; then
      _pass "CVE-SCAN-03: a scanner covering 0 packages exits 2 (broken), not 0 (clean)"
    else
      _fail "CVE-SCAN-03: zero-coverage scan returned ${_cve_rc}, expected 2 — fail-open regression"
    fi
    rm -rf "$_cve_tmp"
  else
    _skip "CVE-SCAN-03: zero-coverage behaviour" "jq not available"
  fi
else
  _skip "CVE-SCAN-01: coverage assertion" "scripts/scan-cves.sh not found (no source tree)"
  _skip "CVE-SCAN-02: no-op signature detection" "scripts/scan-cves.sh not found (no source tree)"
  _skip "CVE-SCAN-03: unmatchable-SBOM behaviour" "scripts/scan-cves.sh not found (no source tree)"
fi

# CVE-SCAN-08/09: the same coverage rule, on the IMAGE half of scan-cves.sh.
#
# The SBOM half has asserted coverage since 2026-07-28 (CVE-SCAN-01..03). The
# image half, which .github/workflows/cve-scan.yml drives with --images, did
# NOT: it counted findings out of the report and called an empty one clean, so
# a base image trivy has no matcher for would have been reported CLEAN by the
# very script that exists to refuse exactly that. Nothing compared the two
# halves of one file against each other, so the gap survived the fix.
#
# Same hermetic stub idiom as CVE-SCAN-03. Two sets, both mandatory:
#   08 must-fail — scanner returns success having evaluated 0 OS packages
#   09 must-pass — scanner evaluated real packages and found nothing
# 09 is not padding: an image gate that fails on a clean image gets switched
# off, which is a slower way of having no gate.
if [[ -f "${_cve_src}/scripts/scan-cves.sh" ]] && command -v jq >/dev/null 2>&1; then
  _img_tmp=$(mktemp -d)
  mkdir -p "${_img_tmp}/bin"
  # scan-cves.sh also inventories each image's Go binaries with syft (their
  # trivy coverage is asserted per binary). These stub images carry none.
  cat > "${_img_tmp}/bin/syft" <<'CVEEOF'
#!/usr/bin/env bash
_out=""; while [[ $# -gt 0 ]]; do [[ "$1" == "-o" ]] && _out="${2#syft-json=}"; shift; done
[[ -n "$_out" ]] && echo '{"artifacts":[]}' > "$_out"
exit 0
CVEEOF
  chmod +x "${_img_tmp}/bin/syft"

  # must-fail stub: trivy's real no-op shape — exits 0, writes a result set with
  # no Packages at all. Before this change that produced "CLEAN".
  cat > "${_img_tmp}/bin/trivy" <<'CVEEOF'
#!/usr/bin/env bash
_out=""; while [[ $# -gt 0 ]]; do [[ "$1" == "--output" ]] && _out="$2"; shift; done
echo 'WARN  Unsupported os  family="buildroot"' >&2
[[ -n "$_out" ]] && echo '{"Results":[{"Class":"os-pkgs","Packages":[],"Vulnerabilities":[]}]}' > "$_out"
exit 0
CVEEOF
  chmod +x "${_img_tmp}/bin/trivy"
  set +e
  PATH="${_img_tmp}/bin:$PATH" OUTPUT_DIR="${_img_tmp}/out" \
    ALLOW_FILE="${_img_tmp}/none" "$_cve_sh" --images >"${_img_tmp}/mf.log" 2>&1
  _img_rc=$?
  set -e
  if [[ "$_img_rc" -eq 2 ]] && grep -q 'BLIND SCAN' "${_img_tmp}/mf.log"; then
    _pass "CVE-SCAN-08: an image scanned with 0 package coverage exits 2 (broken), not 0 (clean)"
  elif [[ "$_img_rc" -eq 2 ]]; then
    _fail "CVE-SCAN-08: exit 2 but not from the coverage assertion — a different check fired"
  else
    _fail "CVE-SCAN-08: zero-coverage image scan returned ${_img_rc}, expected 2 — fail-open regression"
  fi

  # must-pass stub: real package coverage, no findings. Must NOT be called broken.
  cat > "${_img_tmp}/bin/trivy" <<'CVEEOF'
#!/usr/bin/env bash
_out=""; while [[ $# -gt 0 ]]; do [[ "$1" == "--output" ]] && _out="$2"; shift; done
[[ -n "$_out" ]] && echo '{"Results":[{"Class":"os-pkgs","Target":"stub (alpine 3.20)","Packages":[{"Name":"musl","Version":"1.2.5"},{"Name":"busybox","Version":"1.36.1"}],"Vulnerabilities":[]}]}' > "$_out"
exit 0
CVEEOF
  chmod +x "${_img_tmp}/bin/trivy"
  set +e
  PATH="${_img_tmp}/bin:$PATH" OUTPUT_DIR="${_img_tmp}/out" \
    ALLOW_FILE="${_img_tmp}/none" "$_cve_sh" --images >"${_img_tmp}/mp.log" 2>&1
  _img_rc=$?
  set -e
  # Assert BEHAVIOUR, not the new wording: a must-pass fixture keyed on a string
  # this change introduces would fail on the pre-fix script too, which conflates
  # "the gate is missing" with "the gate flags everything". It must stay green on
  # both, so that only the must-fail fixture discriminates.
  if [[ "$_img_rc" -eq 0 ]] && ! grep -q 'BLIND SCAN' "${_img_tmp}/mp.log"; then
    _pass "CVE-SCAN-09: an image with real package coverage and no findings still passes"
  else
    _fail "CVE-SCAN-09: covered, clean image returned ${_img_rc} (expected 0) — the gate flags everything$(printf '\n%s' "$(tail -5 "${_img_tmp}/mp.log")" | sed 's/^/      /')"
  fi
  rm -rf "$_img_tmp"
else
  _skip "CVE-SCAN-08: zero-coverage image behaviour" "scan-cves.sh or jq not available"
  _skip "CVE-SCAN-09: covered clean image behaviour" "scan-cves.sh or jq not available"
fi

# CVE-SCAN-05: the enriched-SBOM path. An SBOM carrying the `ga:cve-check`
# marker is read natively (CycloneDX analysis.state), and an entry marked
# exploitable at or above the severity threshold must fail — while a bare SBOM
# without the marker must NOT be believed just because it has a
# `vulnerabilities` array (Buildroot pre-seeds 17 _IGNORE_CVES entries).
if [[ -f "${_cve_src}/scripts/scan-cves.sh" ]] && command -v jq >/dev/null 2>&1; then
  _cve_tmp=$(mktemp -d)
  # 2 components, both with cpe+version -> 100% coverage; one exploitable CRITICAL
  cat > "${_cve_tmp}/enriched.json" <<'CVEEOF'
{"bomFormat":"CycloneDX","specVersion":"1.6","version":1,
 "metadata":{"component":{"type":"operating-system","name":"t"},
             "properties":[{"name":"ga:cve-check","value":"2026-07-28T00:00:00+00:00"}]},
 "components":[{"type":"library","name":"a","version":"1","cpe":"cpe:2.3:a:x:a:1:*:*:*:*:*:*:*"},
               {"type":"library","name":"b","version":"2","cpe":"cpe:2.3:a:x:b:2:*:*:*:*:*:*:*"}],
 "vulnerabilities":[
   {"id":"CVE-2026-7777","analysis":{"state":"exploitable"},
    "ratings":[{"severity":"critical"}],"affects":[{"ref":"a"}]},
   {"id":"CVE-2026-6666","analysis":{"state":"resolved_with_pedigree"},
    "ratings":[{"severity":"critical"}],"affects":[{"ref":"b"}]}]}
CVEEOF
  set +e
  GA_SBOM="${_cve_tmp}/enriched.json" OUTPUT_DIR="${_cve_tmp}/out" \
    ALLOW_FILE="${_cve_tmp}/none" "${_cve_src}/scripts/scan-cves.sh" --sbom --strict \
    >"${_cve_tmp}/log" 2>&1
  _cve_rc=$?
  set -e
  if [[ "$_cve_rc" -eq 1 ]] && grep -q 'CVE-2026-7777' "${_cve_tmp}/log" \
     && ! grep -q 'CVE-2026-6666' "${_cve_tmp}/log"; then
    _pass "CVE-SCAN-05: enriched SBOM — exploitable finding fails --strict, resolved one does not"
  else
    _fail "CVE-SCAN-05: enriched-SBOM path returned ${_cve_rc} (expected 1, only CVE-2026-7777 reported)"
  fi
  rm -rf "$_cve_tmp"
else
  _skip "CVE-SCAN-05: enriched-SBOM path" "scan-cves.sh or jq not available"
fi

# CVE-SCAN-06: ga_build.sh arms the CVE gate with an explicit --strict on the
# scan-cves.sh call itself. Before ADR-0027 D9 the gate was armed by GA_ENV=prod
# reaching the child through the environment — a build-mode variable that could
# silently disarm it. scan-cves.sh is report-only by default, so the flag on the
# call line is the ONLY thing that makes the build fail on findings.
_cve_build="${_cve_src}/scripts/ga_build.sh"
if [[ -f "$_cve_build" ]]; then
  # Comments are stripped first: the explanatory comments around this call
  # mention scan-cves.sh and --strict, and would satisfy a sloppy match. The
  # match is the invocation line (the one naming scan-cves.sh with --sbom).
  if sed 's/#.*//' "$_cve_build" | grep -E 'scan-cves\.sh"?[[:space:]]' | grep -- '--sbom' | grep -q -- '--strict'; then
    _pass "CVE-SCAN-06: ga_build.sh calls scan-cves.sh --sbom with --strict (gate armed on every build)"
  else
    _fail "CVE-SCAN-06: ga_build.sh calls scan-cves.sh without --strict — findings would silently not gate"
  fi
else
  _skip "CVE-SCAN-06: --strict on the build's CVE scan" "ga_build.sh not found (no source tree)"
fi

# CVE-SCAN-07: the scan-cves.sh pipeline must not be followed by `|| true`.
# Appending it makes `true` the last executed command, which RESETS PIPESTATUS
# to (0) — so `_cve_rc` reads 0 even when the scan exited 2, and the prod abort
# never fires. Caught live on the 2026-07-28 bake: the build log shows
# "Result: BROKEN SCAN (exit 2)" immediately followed by "CVE scan complete",
# and the prod build carried on. `set +e` is the correct construct here.
if [[ -f "$_cve_build" ]]; then
  # Comments stripped: the comment above the call quotes '|| true' verbatim.
  _cve_blk=$(sed 's/#.*//' "$_cve_build" \
             | awk '/_cve_rc=0/{inblk=1} inblk{print} inblk && /_cve_rc=\$\{PIPESTATUS/{exit}')
  if [[ -z "$_cve_blk" ]]; then
    _skip "CVE-SCAN-07: PIPESTATUS integrity" "delegation block not found"
  elif echo "$_cve_blk" | grep -qE '\|\|[[:space:]]*true'; then
    _fail "CVE-SCAN-07: '|| true' on the scan pipeline resets PIPESTATUS — the prod gate cannot fire"
  elif echo "$_cve_blk" | grep -q 'set +e'; then
    _pass "CVE-SCAN-07: scan exit code survives to _cve_rc (set +e, no '|| true')"
  else
    _fail "CVE-SCAN-07: scan pipeline neither guarded by 'set +e' nor safe — exit code handling unclear"
  fi
else
  _skip "CVE-SCAN-07: PIPESTATUS integrity" "ga_build.sh not found (no source tree)"
fi

# CVE-SCAN-10/11: the OS gate's two 2026-10-09 extensions RAN on this build, read
# from their own outcome (the summaries they wrote), not from the call site. A
# step that was skipped and a step that found nothing look identical in a log.
#   10  rootfs Go binary scan: >0 Go binaries evaluated, no expected one missing
#   11  per-package coverage: checked, >0 GA-added packages, none broken
_rfs_sum="${OUT}/images/reports/rootfs/summary.json"
_os_sum="${OUT}/images/reports/summary.json"
if command -v jq >/dev/null 2>&1 && [[ -f "$_rfs_sum" ]]; then
  _rfs_n=$(jq -r '.rootfs.go_binaries // 0' "$_rfs_sum" 2>/dev/null || echo 0)
  _rfs_miss=$(jq -r '(.rootfs.missing_expected // ["?"]) | join(",")' "$_rfs_sum" 2>/dev/null || echo "?")
  if [[ "${_rfs_n:-0}" -gt 0 && -z "$_rfs_miss" ]]; then
    _pass "CVE-SCAN-10: rootfs Go binary scan evaluated ${_rfs_n} Go binaries, every expected one among them"
  else
    _fail "CVE-SCAN-10: rootfs Go binary scan evaluated ${_rfs_n} Go binaries, missing expected: '${_rfs_miss}'"
  fi
elif [[ -d "${OUT}/images/reports" ]]; then
  _fail "CVE-SCAN-10: no ${_rfs_sum} — the rootfs Go binary scan did not run on this build"
else
  _skip "CVE-SCAN-10: rootfs Go binary scan ran" "no build reports (not a bake output)"
fi
if command -v jq >/dev/null 2>&1 && [[ -f "$_os_sum" ]]; then
  _pc=$(jq -r '.os.package_coverage | "\(.checked) \(.expected) \(.covered) \(.broken)"' "$_os_sum" 2>/dev/null || echo "false 0 0 1")
  read -r _pc_on _pc_exp _pc_cov _pc_bad <<<"$_pc"
  if [[ "$_pc_on" == "true" && "${_pc_exp:-0}" -gt 0 && "${_pc_bad:-1}" -eq 0 && "$_pc_cov" == "$_pc_exp" ]]; then
    _pass "CVE-SCAN-11: per-package coverage checked — ${_pc_cov}/${_pc_exp} GA-added package symbols covered"
  else
    _fail "CVE-SCAN-11: per-package coverage not proven (checked=${_pc_on} covered=${_pc_cov}/${_pc_exp} broken=${_pc_bad})"
  fi
elif [[ -d "${OUT}/images/reports" ]]; then
  _fail "CVE-SCAN-11: no ${_os_sum} — the OS SBOM scan did not write its summary on this build"
else
  _skip "CVE-SCAN-11: per-package coverage ran" "no build reports (not a bake output)"
fi

# =========================================================================
# SBOM fail-closed: a prod release must carry a CycloneDX SBOM with real
# coverage. Same fail-closed prod rule as ROOTPW-01 / CVE-SCAN. (#772)
# =========================================================================
_sbom_src="${_cve_src:-$(cd "$(dirname "$0")/../.." && pwd)}"
_gab="${_sbom_src}/scripts/ga_build.sh"
_crel="${_sbom_src}/scripts/create-release.sh"

# SBOM-01: the gate exists, asserts COMPONENT COVERAGE (not just exit code), and
# is wired at the call site via PIPESTATUS — so the `generate_sbom | tee`
# pipeline cannot hide a failure (a bare `return 1` would report tee's status).
if [[ -f "$_gab" ]] \
   && grep -q 'assert_prod_sbom()' "$_gab" \
   && grep -qE 'components' "$_gab" \
   && grep -qE 'ZERO components|components.*-eq 0|-eq 0' "$_gab" \
   && grep -qE '_sbom_rc=\$\{PIPESTATUS\[0\]\}' "$_gab" \
   && grep -qE 'assert_prod_sbom "\$_sbom_rc"' "$_gab"; then
  _pass "SBOM-01: prod SBOM gate asserts component coverage + is wired via PIPESTATUS (not the tee exit)"
else
  _fail "SBOM-01: prod SBOM fail-closed gate missing or not wired past the tee pipeline"
fi

# SBOM-02: create-release refuses to stage a prod release without the SBOM.
if [[ -f "$_crel" ]] \
   && grep -qE 'sbom-cyclonedx\.json' "$_crel" \
   && grep -qE '_prod_' "$_crel" \
   && grep -qE 'exit 1' "$_crel"; then
  _pass "SBOM-02: create-release fails closed on a prod release with no CycloneDX SBOM"
else
  _fail "SBOM-02: create-release still stages a prod release without the SBOM"
fi

# SBOM-03: drive the LIVE assert_prod_sbom (extracted from ga_build.sh, not a
# copy) — it must go RED on an absent and a zero-component SBOM, and GREEN on a
# real one. This is the red+green proof committed as a fixture (norms 6/45/51).
if command -v jq &>/dev/null && [[ -f "$_gab" ]] && grep -q 'assert_prod_sbom()' "$_gab"; then
  _sb_tmp="$(mktemp -d)"
  sed -n '/^assert_prod_sbom() {/,/^}/p' "$_gab" > "${_sb_tmp}/fn.sh"
  printf '. "$1"\nassert_prod_sbom "${2:-0}"\n' > "${_sb_tmp}/drive.sh"
  mkdir -p "${_sb_tmp}/images"
  # (a) no SBOM -> non-zero (no GA_ENV set: the gate must not depend on one)
  _rc_absent=$(OUT="${_sb_tmp}" bash "${_sb_tmp}/drive.sh" "${_sb_tmp}/fn.sh" >/dev/null 2>&1; echo $?)
  # (b) zero-component SBOM -> non-zero
  echo '{"components":[]}' > "${_sb_tmp}/images/sbom-cyclonedx.json"
  _rc_zero=$(OUT="${_sb_tmp}" bash "${_sb_tmp}/drive.sh" "${_sb_tmp}/fn.sh" >/dev/null 2>&1; echo $?)
  # (c) real SBOM (1 component) -> zero (green)
  echo '{"components":[{"name":"busybox","version":"1.36"}]}' > "${_sb_tmp}/images/sbom-cyclonedx.json"
  _rc_ok=$(OUT="${_sb_tmp}" bash "${_sb_tmp}/drive.sh" "${_sb_tmp}/fn.sh" >/dev/null 2>&1; echo $?)
  if [[ "$_rc_absent" -ne 0 && "$_rc_zero" -ne 0 && "$_rc_ok" -eq 0 ]]; then
    _pass "SBOM-03: assert_prod_sbom red on absent + zero-component SBOM, green on a real one (no build mode)"
  else
    _fail "SBOM-03: assert_prod_sbom fail-closed broken (absent=${_rc_absent} zero=${_rc_zero} ok=${_rc_ok}; want !0 !0 0)"
  fi
  rm -rf "$_sb_tmp"
else
  _skip "SBOM-03: assert_prod_sbom functional red/green" "jq or ga_build.sh not available"
fi

# =========================================================================
# U-Boot: boot must not be interruptible on a shipped device (review finding #9)
#
# Any CONFIG_BOOTDELAY >= 0 opens a serial window in which a keypress drops to
# the U-Boot prompt; from there bootargs can be edited (init=/bin/sh) and every
# OS-level control is bypassed. With an unencrypted rootfs carrying fleet-shared
# secrets that is a fleet compromise. U-Boot boot/Kconfig: "-2 = autoboot with
# no delay and not check for abort".
# =========================================================================
# THE BUILT BOARD's fragment (the iHost's for the iHost; the DSGW-210 has its own)
_ub_cfg="${_cve_src}/$(ga_board_var BOARD_BASE "$_RBT_BOARD" 2>/dev/null || echo __no_such_board__)/uboot.config"
if [[ -f "$_ub_cfg" ]]; then
  # Last uncommented assignment wins in a kconfig fragment.
  _ub_val=$(grep -E '^[[:space:]]*CONFIG_BOOTDELAY=' "$_ub_cfg" | tail -1 | cut -d= -f2 | tr -d ' ')
  if [[ -z "$_ub_val" ]]; then
    _pass "UBOOT-01: board config sets no BOOTDELAY (inherits HAOS default -2)"
  elif [[ "$_ub_val" == "-2" ]]; then
    _pass "UBOOT-01: CONFIG_BOOTDELAY=-2 — boot is not interruptible"
  else
    _fail "UBOOT-01: CONFIG_BOOTDELAY=${_ub_val} — interruptible boot = physical root via the U-Boot prompt"
  fi
else
  _skip "UBOOT-01: bootdelay" "${_RBT_BOARD} uboot.config not found (no source tree)"
fi
# UBOOT-02: verify it survived into the generated U-Boot config, if one exists.
_ub_built=$(ls -d "${OUT}"/build/uboot-*/.config 2>/dev/null | head -1 || true)
if [[ -n "$_ub_built" && -f "$_ub_built" ]]; then
  _ub_bval=$(grep -E '^CONFIG_BOOTDELAY=' "$_ub_built" | tail -1 | cut -d= -f2 | tr -d ' ')
  if [[ "$_ub_bval" == "-2" ]]; then
    _pass "UBOOT-02: built U-Boot .config carries BOOTDELAY=-2"
  else
    _fail "UBOOT-02: built U-Boot .config has BOOTDELAY=${_ub_bval:-unset} — the fragment did not take effect"
  fi
else
  _skip "UBOOT-02: built U-Boot config" "no uboot build dir (source tree only)"
fi

# EMBA-01: the firmware analysis must fail closed too. EMBA is the coverage path
# for the ~30% of shipped packages that carry no usable CPE (measured 2026-07-28:
# NVD has no CPE for most of them, and several apparent matches are different
# products). A run that produced no report must read as broken, not as clean —
# same rule as the CVE scan. Comments stripped before matching: the rationale
# comment quotes the strings being searched for.
_emba_sh="${_cve_src}/scripts/run-emba.sh"
if [[ -f "$_emba_sh" ]]; then
  _emba_body=$(sed 's/#.*//' "$_emba_sh")
  if echo "$_emba_body" | grep -q 'html-report/index.html' \
     && echo "$_emba_body" | grep -qE 'BROKEN ANALYSIS' \
     && echo "$_emba_body" | grep -qE '^[[:space:]]*exit 2$'; then
    _pass "EMBA-01: run-emba.sh verifies a report exists and exits 2 when it does not"
  else
    _fail "EMBA-01: run-emba.sh does not verify its own output — a no-op run could read as clean"
  fi
else
  _skip "EMBA-01: firmware analysis fail-closed" "scripts/run-emba.sh not found"
fi

# CVE-SCAN-04: the allowlist exists and every active entry carries an expiry date
_cve_allow="${_cve_src}/.cve-allowlist"
if [[ -f "$_cve_allow" ]]; then
  _cve_bad=$(grep -vE '^[[:space:]]*(#|$)' "$_cve_allow" 2>/dev/null \
             | grep -vcE '^[[:space:]]*CVE-[0-9]{4}-[0-9]+[[:space:]]+[^[:space:]]+[[:space:]]+[0-9]{4}-[0-9]{2}-[0-9]{2}[[:space:]]' || true)
  if [[ "${_cve_bad:-0}" -eq 0 ]]; then
    _pass "CVE-SCAN-04: every .cve-allowlist entry has an owner and an expiry date"
  else
    _fail "CVE-SCAN-04: ${_cve_bad} allowlist entr(ies) lack owner/expiry — they will not suppress"
  fi
else
  _skip "CVE-SCAN-04: allowlist format" ".cve-allowlist not found (no source tree)"
fi

# =========================================================================
# Audio capture disabled (GDPR evidence)
# =========================================================================
# GA BOS ships the Linux sound subsystem compiled OUT, so a device has no
# audio capture path at all. This is the build-time gate for that claim; the
# on-device counterpart is tests/ga_tests/audio_disabled/test.sh.
#
# It needs guarding because the BASE kernel config
# (buildroot-ihost/board/sonoff/kernel-rockchip.config) explicitly ENABLES
# sound — including CONFIG_SND_SOC_ROCKCHIP_PDM, the digital-microphone
# controller. Sound is off only because board/sonoff/ihost/kernel.config is
# merged LAST in BR2_LINUX_KERNEL_CONFIG_FRAGMENT_FILES and overrides it.
# Reorder that list and microphone capture comes back silently.
echo ""
echo "--- Audio capture disabled ---"

# Prefer the archived artifact, fall back to the live build tree.
_kcfg="${OUT}/images/configs/kernel.config"
[[ -f "$_kcfg" ]] || _kcfg="$(ls -d "${OUT}"/build/linux-*/.config 2>/dev/null | head -n 1 || true)"

if [[ -n "$_kcfg" && -f "$_kcfg" ]]; then
  # AUD-01: sound subsystem positively declared off
  grep -q '^# CONFIG_SOUND is not set' "$_kcfg" \
    && _pass "AUD-01: kernel built with CONFIG_SOUND off" \
    || _fail "AUD-01: CONFIG_SOUND is NOT disabled — device would gain an audio stack (GDPR)"

  # AUD-02: no enabled SND symbol at all.
  # Do NOT assert '# CONFIG_SND is not set': with CONFIG_SOUND off, Kconfig
  # omits the CONFIG_SND line entirely instead of emitting an is-not-set
  # comment. Absence of any ENABLED symbol is the correct assertion.
  # This also covers CONFIG_SND_USB_AUDIO, i.e. a USB microphone dongle.
  if grep -qE '^CONFIG_SND' "$_kcfg"; then
    _fail "AUD-02: enabled CONFIG_SND* symbols found: $(grep -cE '^CONFIG_SND' "$_kcfg") — audio capture possible (GDPR)"
  else
    _pass "AUD-02: no CONFIG_SND* symbol enabled (covers onboard codec + USB audio)"
  fi

  # AUD-03: the PDM digital-microphone controller specifically
  grep -qE '^CONFIG_SND_SOC_ROCKCHIP_PDM=' "$_kcfg" \
    && _fail "AUD-03: CONFIG_SND_SOC_ROCKCHIP_PDM enabled — digital microphone controller is in the kernel" \
    || _pass "AUD-03: PDM digital-microphone controller not built"
else
  _skip "AUD-01: kernel CONFIG_SOUND off" "no kernel .config found under $OUT"
  _skip "AUD-02: no CONFIG_SND* enabled" "no kernel .config found under $OUT"
  _skip "AUD-03: PDM controller not built" "no kernel .config found under $OUT"
fi

# AUD-04: nothing to modprobe back in. This is the difference between "off"
# and "impossible" — with no snd module on disk, root cannot restore a capture
# path, neither for the onboard codec nor for a plugged-in USB microphone.
_snd_mods="$(find "${TARGET}/lib/modules" "${TARGET}/usr/lib/modules" -name 'snd*' 2>/dev/null | head -n 5)"
if [[ -n "$_snd_mods" ]]; then
  _fail "AUD-04: snd modules present in target module tree — capture can be modprobed back: $(echo "$_snd_mods" | tr '\n' ' ')"
else
  _pass "AUD-04: no snd modules in target module tree (modprobe cannot restore capture)"
fi

# AUD-05: the leftover playback unit stays masked.
# Masked at build time via a rootfs-overlay symlink to /dev/null — a runtime
# `ln` in ga-overlay-init failed on the read-only rootfs (observed 2026-05-11
# on a v1.2 canary). Formerly CFG-25, which grepped ga-overlay-init for the
# string 'audio-setup' and matched only the COMMENT left behind by that move,
# so it could never fail. Assert the actual symlink.
if [[ -L "${TARGET}/etc/systemd/system/audio-setup.service" \
      && "$(readlink "${TARGET}/etc/systemd/system/audio-setup.service")" == "/dev/null" ]]; then
  _pass "AUD-05: audio-setup.service masked (symlink -> /dev/null)"
else
  _fail "AUD-05: audio-setup.service NOT masked — expected /etc/systemd/system/audio-setup.service -> /dev/null"
fi

# =========================================================================
# RAUC slot visibility (Odoo #561) — the /share bridge that lets ga_manager
# and the fleet-manager see BOTH slots, not just the active letter that
# Supervisor /os/info reports.
# =========================================================================
echo ""
echo "--- RAUC slot visibility ---"

COL="${TARGET}/usr/libexec/ga-rauc-slots"
# Match against CODE only. The collector's header documents why it does NOT
# use --output-format=json; grepping the whole file would read that comment as
# the thing it warns about.
col_code() { grep -v '^[[:space:]]*#' "$COL" 2>/dev/null; }

# SLOT-01: collector present + executable
if [[ -x "$COL" ]]; then
  _pass "SLOT-01: ga-rauc-slots collector present + executable"
else
  _fail "SLOT-01: ga-rauc-slots collector missing or not executable at /usr/libexec/ga-rauc-slots"
fi

# SLOT-02: both units shipped
if [[ -f "${TARGET}/usr/lib/systemd/system/ga-rauc-slots.service" \
      && -f "${TARGET}/usr/lib/systemd/system/ga-rauc-slots.timer" ]]; then
  _pass "SLOT-02: ga-rauc-slots service + timer units present"
else
  _fail "SLOT-02: ga-rauc-slots.service / .timer missing from /usr/lib/systemd/system"
fi

# SLOT-03: timer actually enabled — a shipped-but-unenabled timer publishes
# nothing, and the addon would report slot state as permanently unknown.
if [[ -L "${TARGET}/etc/systemd/system/timers.target.wants/ga-rauc-slots.timer" ]]; then
  _pass "SLOT-03: ga-rauc-slots.timer enabled (timers.target.wants symlink)"
else
  _fail "SLOT-03: ga-rauc-slots.timer NOT enabled — no timers.target.wants symlink"
fi

# SLOT-04: --detailed is load-bearing. Without it rauc omits every
# slot_status block, so installed_timestamp is absent for BOTH slots and
# every slot looks never-installed — i.e. rollback would be reported
# impossible on healthy devices.
if col_code | grep -q -- '--detailed'; then
  _pass "SLOT-04: collector calls rauc status --detailed (install history)"
else
  _fail "SLOT-04: collector missing --detailed — slot install history would be empty"
fi

# SLOT-05: the json output format is compiled OUT of our rauc
# (BR2_PACKAGE_RAUC_JSON not set) and calling it aborts the process, so the
# collector must use the shell formatter. Cross-checked against the actual
# build config when it is readable.
if col_code | grep -q -- '--output-format=shell'; then
  _pass "SLOT-05a: collector uses rauc's shell output format"
else
  _fail "SLOT-05a: collector does not use --output-format=shell"
fi

BR_CONFIG="${OUT}/.config"
if [[ -f "$BR_CONFIG" ]]; then
  if grep -q '^BR2_PACKAGE_RAUC_JSON=y' "$BR_CONFIG"; then
    _pass "SLOT-05b: rauc json support is built in (collector may use either format)"
  elif col_code | grep -q -- '--output-format=json'; then
    _fail "SLOT-05b: collector asks rauc for json but BR2_PACKAGE_RAUC_JSON is not set — rauc aborts with 'json support is disabled'"
  else
    _pass "SLOT-05b: rauc json disabled in config and collector does not request it"
  fi
else
  _skip "SLOT-05b: rauc json config cross-check" "no .config at ${BR_CONFIG}"
fi

# SLOT-06: publishes through the symlink-safe helper (Vuln-2) rather than a
# bare redirect. Named for /share, but what it does — stage in a root-only dir,
# then rename() so a symlink at the target is replaced instead of followed — is
# generic and wanted for the add-on data dir too.
if col_code | grep -q 'ga-share-publish'; then
  _pass "SLOT-06: publishes via ga-share-publish (atomic, symlink-safe)"
else
  _fail "SLOT-06: collector does not publish through ga-share-publish"
fi

# SLOT-07: the add-on-private path the ga_manager addon reads as /data.
# NOT /share: this file is the input to a rollback decision, and /share is
# mapped rw by every add-on that declares `share:rw` — all of them running as
# host uid 0, so permissions inside /share protect nothing. Whoever is on that
# bus could forge "rollback.possible: true" onto a device whose second slot is
# empty and have an operator brick it.
#
# Three installed add-ons carry that mapping on the current image and all are
# ours, so this is not a live exposure. It is a structural one: the membership
# of the bus is not ours to control, because a community add-on the customer
# installs joins it by declaring one line of metadata. Same reasoning and same
# channel as the per-device Loki credential and the device identity (OS#280).
if col_code | grep -qF 'ga_data_root_or_unresolved)/*_ga_manager'; then
  _pass "SLOT-07a: publishes to the add-on-private data dir (slug-tolerant glob)"
else
  _fail "SLOT-07a: collector does not target <resolved data root>/*_ga_manager"
fi

if col_code | grep -q 'supervisor/share'; then
  _fail "SLOT-07b: collector writes the slot picture into the add-on-writable /share — forgeable by any share:rw add-on"
else
  _pass "SLOT-07b: slot picture never written to the add-on-writable /share"
fi

# SLOT-08: rauc output is parsed, never executed. raucdb-update does
# `eval "$(rauc status ...)"`; new root services should not copy that.
# The one sanctioned `.` is the fixed-path data-root resolver (Odoo #1610): a file shipped
# in the image, not command output.
# Exact allow-list: a line is exempt only if it IS that sourcing line, nothing else on it.
if col_code | grep -Ev '^[[:space:]]*\. "\$\{GA_DATA_ROOT_LIB:-/usr/libexec/ga-data-root\.sh\}"[[:space:]]*$' | grep -Eq '(^|[^[:alnum:]_])(eval|source)[[:space:]]|^[[:space:]]*\.[[:space:]]'; then
  _fail "SLOT-08: collector evals/sources command output — root code-execution surface"
else
  _pass "SLOT-08: collector parses rauc output instead of eval'ing it"
fi

# =========================================================================
# Summary
# =========================================================================
# =========================================================================
# WP7 — USB host port closed by default + WiFi MAC not randomized (ADR-0029)
# Checks the BUILT rootfs ($TARGET) + the board cmdline ($SRC). The device
# suite usb_net_posture proves the extraction goes red on a mutation (rule 45);
# here we assert the shipped artefacts are present in the image.
# =========================================================================
echo ""
echo "--- USB + MAC posture (ADR-0029 D3/D6) ---"

# The BOARD's own files (until WP4b this read the iHost's cmdline.txt whatever
# board was built, so on another board it judged a file that board does not ship).
_BOARD_BASE="${SRC:-.}/$(ga_board_var BOARD_BASE "$_RBT_BOARD" 2>/dev/null || echo __no_such_board__)"
_CMDLINE="${_BOARD_BASE}/cmdline.txt"
grep -qE 'usbcore\.authorized_default=0' "$_CMDLINE" 2>/dev/null \
  && _pass "USB-01: cmdline closes the host data path (usbcore.authorized_default=0)" \
  || _fail "USB-01: cmdline missing usbcore.authorized_default=0 — host port open by default"

# USB-01b: the boot script sets it and appends it AFTER ${cmdline} in BOTH slots'
# bootargs (the kernel keeps the last occurrence, so a device-side cmdline.txt
# cannot reopen the port). Both boards do this; the DSGW-210 does it ONLY here.
_USH="${_BOARD_BASE}/uboot-boot.ush"
if grep -qE '^setenv bootargs_ga "usbcore\.authorized_default=0"' "$_USH" 2>/dev/null \
   && [[ "$(grep -cE 'rauc\.slot=[AB] \$\{cmdline\} \$\{bootargs_ga\}"' "$_USH" 2>/dev/null)" == 2 ]]; then
  _pass "USB-01b: the boot script closes the host data path in both slots (bootargs_ga after cmdline)"
else
  _fail "USB-01b: the boot script (${_USH##*/}) does not append usbcore.authorized_default=0 after cmdline in both slots"
fi

if [[ -x "${TARGET}/usr/libexec/ga-usb-authorize" ]]; then
  _pass "USB-02: ga-usb-authorize helper present + executable"
else
  _fail "USB-02: ga-usb-authorize helper missing/not executable"
fi

if grep -q 'ga-usb-authorize' "${TARGET}/usr/lib/udev/rules.d/80-ga-usb-authorize.rules" 2>/dev/null; then
  _pass "USB-03: udev authorize rule present"
else
  _fail "USB-03: udev authorize rule missing"
fi

if [[ -f "${TARGET}/usr/share/ga-usb-allowlist" ]] \
   && ! grep -qviE '^[[:space:]]*(#|$)' "${TARGET}/usr/share/ga-usb-allowlist" 2>/dev/null; then
  _pass "USB-04: allowlist shipped and EMPTY by default"
else
  _fail "USB-04: allowlist missing or non-empty by default"
fi

_NM="$NM_CONF"
grep -qE '^\s*wifi\.cloned-mac-address\s*=\s*permanent' "$_NM" 2>/dev/null \
  && _pass "MAC-01: NetworkManager pins the permanent WiFi MAC" \
  || _fail "MAC-01: NetworkManager.conf does not pin wifi.cloned-mac-address=permanent"
grep -qE '^\s*wifi\.scan-rand-mac-address\s*=\s*no' "$_NM" 2>/dev/null \
  && _pass "MAC-02: scan-time MAC randomization disabled" \
  || _fail "MAC-02: NetworkManager.conf does not set wifi.scan-rand-mac-address=no"
rm -f "$NM_CONF"

# =========================================================================
# Go toolchain consistency (GOTC)
# =========================================================================
# Buildroot does not recompile a package when host-go changes. BOSv1.5.0-rc4
# shipped netbird, os-agent and runc built with go1.26.5 next to six binaries
# built with go1.26.8, because #710 moved buildroot to go1.26.8 and `update`
# bakes reused the old build dirs. These checks compare the two sources that
# claim the toolchain version: buildroot's GO_VERSION pin (source) and the Go
# version embedded in every Go binary in target/ (artefact). The verdict logic
# is scripts/lib/go-toolchain.sh, held to its fixtures by
# tests/ga_tests/build/go_toolchain/selftest.sh.
echo ""
echo "--- Shared libraries: every NEEDED library exists in the rootfs ---"
# ELF-01 (BOSv1.6.3-dev2, 2026-12-21): an `update` bake after a package removal shipped iproute2
# needing libtirpc.so.3, which the image no longer had (`ip` dead on the device, build tests green).
# The verdict logic is scripts/lib/needed-libs.sh, held to its fixtures by
# tests/ga_tests/build/needed_libs/selftest.sh. readelf: the build's cross readelf, else the host's.
_nl_lib="${SRC:-$(cd "$(dirname "$0")/../.." && pwd)}/scripts/lib/needed-libs.sh"
if [[ ! -d "$TARGET" ]]; then
  _skip "ELF-01: every NEEDED library exists" "no target/ under $OUT"
elif [[ ! -f "$_nl_lib" ]]; then
  _fail "ELF-00: needed-libs lib missing at $_nl_lib - the check cannot run"
else
  # shellcheck source=../../scripts/lib/needed-libs.sh
  . "$_nl_lib"
  _nl_re="$(ls "${OUT}"/host/bin/*-readelf 2>/dev/null | head -n 1)"
  "$_nl_re" --version >/dev/null 2>&1 || _nl_re=""
  _nl_out="$(ga_needed_libs_scan "$TARGET" "$_nl_re")"; _nl_rc=$?
  _nl_sum="$(tail -n 1 <<<"$_nl_out")"
  _nl_elf="$(sed -n 's/^#SCAN elf=\([0-9]*\).*/\1/p' <<<"$_nl_sum")"
  _nl_empty="$(sed -n 's/.* empty=\([0-9]*\).*/\1/p' <<<"$_nl_sum")"
  if [[ "$_nl_rc" == 2 ]]; then
    _fail "ELF-01: cannot check the rootfs libraries: ${_nl_sum#\#SCAN }"
  elif [[ "${_nl_elf:-0}" == 0 && "${_nl_empty:-0}" -gt 0 ]]; then
    _skip "ELF-01: every NEEDED library exists" "stripped fixture: ${_nl_empty} executables are zero-byte stand-ins, no ELF to read (tests/gates/build_tests_board_matrix)"
  elif [[ "${_nl_elf:-0}" == 0 ]]; then
    _fail "ELF-01: zero ELF files inspected under $TARGET - the scan saw nothing (fail closed)"
  elif [[ "$_nl_rc" == 0 ]]; then
    _pass "ELF-01: every NEEDED library of ${_nl_elf} ELF files exists in the rootfs"
  else
    _fail "ELF-01: ELF files need libraries the rootfs does not have (a stale build dir? rebuild the package or bake mode=full): $(grep '^MISSING' <<<"$_nl_out" | head -n 8 | tr '\n' ';')"
  fi
fi

echo ""
echo "--- Go toolchain consistency ---"
_gotc_lib="${SRC:-$(cd "$(dirname "$0")/../.." && pwd)}/scripts/lib/go-toolchain.sh"
if [[ ! -d "$TARGET" ]]; then
  _skip "GOTC-01..05: Go toolchain consistency" "no target/ under $OUT"
elif [[ ! -f "$_gotc_lib" ]]; then
  _fail "GOTC-00: go-toolchain lib missing at $_gotc_lib — the check cannot run"
else
  # shellcheck source=../../scripts/lib/go-toolchain.sh
  . "$_gotc_lib"
  _gotc_br="${BUILDROOT_DIR:-${_RBT_ROOT}/${GA_HAOS_DIR:-.}/buildroot}"
  _gotc_ext="${BR2EXT_NETBIRD:-${_RBT_ROOT}/${GA_LAYER_DIR}}"
  _gotc_exp="$(ga_go_expected_version "$_gotc_br" "$_gotc_ext" 2>/dev/null || true)"
  if [[ -n "$_gotc_exp" ]]; then
    _pass "GOTC-01: the build's Go version is ${_gotc_exp} (GO_VERSION in ${_gotc_br}/package/go/go.mk, raised to GA_GO_VERSION_FLOOR in ${_gotc_ext}/go-floor.mk)"
  else
    _fail "GOTC-01: cannot read GO_VERSION from ${_gotc_br:-<no buildroot dir>}/package/go/go.mk or GA_GO_VERSION_FLOOR from ${_gotc_ext}/go-floor.mk"
  fi

  _gotc_go="${OUT}/host/bin/go"
  _gotc_host="$(GOTOOLCHAIN=local "$_gotc_go" version 2>/dev/null | awk '{print $3}')"
  if [[ -z "$_gotc_exp" ]]; then
    _fail "GOTC-02: no expected Go version to compare host-go against"
  elif [[ "$_gotc_host" == "go${_gotc_exp}" ]]; then
    _pass "GOTC-02: host-go in this build is go${_gotc_exp}"
  else
    _fail "GOTC-02: host-go in this build is ${_gotc_host:-<missing: $_gotc_go>}, buildroot pins go${_gotc_exp}"
  fi

  if [[ -z "$_gotc_exp" || ! -x "$_gotc_go" ]]; then
    _fail "GOTC-03: cannot scan target/ for Go binaries (no expected version or no host-go)"
  else
    _gotc_scan="$(ga_go_scan "$TARGET" "$_gotc_go")"
    _gotc_off="$(printf '%s\n' "$_gotc_scan" | ga_go_toolchain_verdict "$_gotc_exp"; echo "rc=$?")"
    _gotc_rc="${_gotc_off##*rc=}"
    _gotc_off="${_gotc_off%rc=*}"
    _gotc_n="$(printf '%s\n' "$_gotc_scan" | grep -c ': go' || true)"
    if [[ -f "${TARGET}/usr/bin/netbird" ]] && ! grep -q '^usr/bin/netbird: ' <<<"$_gotc_scan"; then
      _fail "GOTC-03: the scan did not recognise usr/bin/netbird as a Go binary — the reader is broken, not the image"
    elif [[ "$_gotc_rc" == "0" ]]; then
      _pass "GOTC-03: all ${_gotc_n} Go binaries in target/ embed go${_gotc_exp}"
    elif [[ "$_gotc_rc" == "2" ]]; then
      _fail "GOTC-03: zero Go binaries found in target/ — a scan over nothing is not a pass"
    else
      _fail "GOTC-03: Go binaries built with another toolchain than go${_gotc_exp} (rebuild them: ga_build.sh dircleans host-go packages on a toolchain change):"
      printf '%s' "$_gotc_off" | sed 's/^/          /'
    fi
  fi

  # GOTC-04: a pinned MINIMUM, independent of GOTC-03. GOTC-03 only proves the
  # binaries match buildroot's pin, so a consistent-but-old toolchain (every
  # binary on go1.26.8) passes it. GO-2026-6604/6612 are fixed in go1.26.9; the
  # floor lives in buildroot-external/go-floor.mk and is itself held to >= 1.26.9
  # by tests/ga_tests/build/go_toolchain/inputs_check.sh.
  _gotc_floor="$(ga_go_floor_version "$_gotc_ext" 2>/dev/null || true)"
  if [[ -z "$_gotc_floor" || ! -x "$_gotc_go" ]]; then
    _fail "GOTC-04: cannot scan target/ against the Go floor (floor '${_gotc_floor:-<unreadable: ${_gotc_ext}/go-floor.mk>}', host-go ${_gotc_go})"
  else
    _gotc_scan="${_gotc_scan:-$(ga_go_scan "$TARGET" "$_gotc_go")}"
    _gotc_off="$(printf '%s\n' "$_gotc_scan" | ga_go_floor_verdict "$_gotc_floor"; echo "rc=$?")"
    _gotc_rc="${_gotc_off##*rc=}"
    _gotc_off="${_gotc_off%rc=*}"
    if [[ "$_gotc_rc" == "0" ]]; then
      _pass "GOTC-04: every one of $(printf '%s\n' "$_gotc_scan" | grep -c ': go' || true) Go binaries in target/ embeds go >= ${_gotc_floor}"
    elif [[ "$_gotc_rc" == "2" ]]; then
      _fail "GOTC-04: zero Go binaries found in target/ - a scan over nothing is not a pass"
    else
      _fail "GOTC-04: Go binaries older than go${_gotc_floor} (GO-2026-6604 / GO-2026-6612 are fixed in go1.26.9):"
      printf '%s' "$_gotc_off" | sed 's/^/          /'
    fi
  fi

  # GOTC-05: the vendored golang.org/x/* modules inside every Go binary. The Go
  # toolchain floor (GOTC-04) says nothing about them: BOSv1.5.1-rc2 had
  # x/net 0.55-0.59 (GO-2026-6612, Critical, fixed 0.60.0) and x/crypto 0.48
  # (GHSA-rm3j-f69w-wqmq, Critical) in containerd, docker, netbird and telegraf
  # on go1.26.9. The floors are buildroot-external/go-modfloor.mk (the same
  # lines scripts/go-modbump.sh applies at build time) and are themselves held
  # to pinned minimums by tests/ga_tests/build/go_toolchain/inputs_check.sh.
  _gotc_mfl="$(ga_go_modfloor_list "$_gotc_ext" 2>/dev/null || true)"
  # pinned, expiring exemptions (go-modfloor.exempt): see ga_go_modfloor_verdict
  _gotc_xmp="$(ga_go_modfloor_exempt_list "$_gotc_ext" 2>/dev/null || true)"
  if [[ -z "$_gotc_mfl" || ! -x "$_gotc_go" ]]; then
    _fail "GOTC-05: cannot scan target/ against the module floors (floors '${_gotc_mfl:+read}${_gotc_mfl:-<unreadable: ${_gotc_ext}/go-modfloor.mk>}', host-go ${_gotc_go})"
  else
    _gotc_mods="$(ga_go_scan_mods "$TARGET" "$_gotc_go")"
    # the counters are set inside the pipeline's subshell: read them there
    _gotc_off="$(printf '%s\n' "$_gotc_mods" | { ga_go_modfloor_verdict "$_gotc_mfl" "$_gotc_xmp"; _r=$?; echo "meta=${GA_GO_MODS_SEEN}/${GA_GO_SCANNED}/${GA_GO_EXEMPTED}/rc=${_r}"; })"
    _gotc_meta="${_gotc_off##*meta=}"
    _gotc_off="${_gotc_off%meta=*}"
    _gotc_rc="${_gotc_meta##*/rc=}"
    GA_GO_MODS_SEEN="${_gotc_meta%%/*}"
    GA_GO_SCANNED="${_gotc_meta#*/}"; GA_GO_SCANNED="${GA_GO_SCANNED%%/*}"
    _gotc_nex="${_gotc_meta%/rc=*}"; _gotc_nex="${_gotc_nex##*/}"
    if [[ "$_gotc_rc" == "2" ]]; then
      _fail "GOTC-05: zero Go binaries found in target/ - a scan over nothing is not a pass"
    elif [[ "${GA_GO_MODS_SEEN:-0}" -eq 0 ]]; then
      _fail "GOTC-05: the scan read no golang.org/x/{net,crypto,text,mod} entry from any binary - the reader is broken, not the image"
    elif [[ "$_gotc_rc" == "0" ]]; then
      _pass "GOTC-05: ${GA_GO_MODS_SEEN} vendored x/{net,crypto,text,mod} entries in ${GA_GO_SCANNED} Go binaries are all at or above their floors (${_gotc_nex} below-floor entries allowed by a pinned, unexpired go-modfloor.exempt entry)"
    else
      _fail "GOTC-05: Go binaries embed a vendored module below its floor (go-modfloor.mk; rebuild: ga_build.sh dircleans Go packages when the floors change):"
      printf '%s' "$_gotc_off" | sed 's/^/          /'
    fi
  fi
fi

# TEL-VER-01: telegraf.mk stamps its pinned version into the binary (Odoo #1219:
# it reported "unknown"). The binary itself cannot be read here: -trimpath keeps
# the ldflags out of the Go build info and the build host cannot run a target
# binary. So a missing or different stamp in the .mk is a FAIL, and a present one
# is a SKIP, not a PASS; TEL-VER-02 (device, telemetry suite) reads the binary.
_tg_mk="${_RBT_ROOT}/buildroot-external/package/telegraf/telegraf.mk"
if [[ ! -f "${TARGET}/usr/bin/telegraf" ]]; then
  _skip "TEL-VER-01" "no telegraf binary in this target"
elif [[ ! -f "$_tg_mk" ]]; then
  _fail "TEL-VER-01: telegraf.mk not found - cannot check the version stamp"
else
  _tg_pin=$(sed -n 's/^TELEGRAF_VERSION[[:space:]]*=[[:space:]]*//p' "$_tg_mk")
  if [[ -z "$_tg_pin" ]]; then
    _fail "TEL-VER-01: no TELEGRAF_VERSION in telegraf.mk"
  elif ! grep -qE '^TELEGRAF_LDFLAGS[[:space:]]*\+=.*-X github\.com/influxdata/telegraf/internal\.Version=\$\(TELEGRAF_VERSION\)([[:space:]]|$)' "$_tg_mk"; then
    _fail "TEL-VER-01: telegraf.mk does not stamp internal.Version from TELEGRAF_VERSION - telegraf ${_tg_pin} will report 'unknown'"
  else
    _skip "TEL-VER-01" "stamp for ${_tg_pin} is set in telegraf.mk; the target binary cannot be read on the build host, see TEL-VER-02 on the device"
  fi
fi
# end TEL-VER-01

# --- Host firewall present and correct on THIS board's image (Odoo #1591) ---
# One shared gate + unit (buildroot-external); a board supplies only its NIC names. The checker
# reads this target tree and renders the ruleset with the target's own gate (see
# tests/gates/board_firewall/check.sh, red/green: its selftest.sh).
_fwb_chk="${_RBT_ROOT}/tests/gates/board_firewall/check.sh"
if [[ ! -x "$_fwb_chk" ]]; then
  _fail "FWB-00: board firewall checker missing (${_fwb_chk})"
else
  _fwb_rc=0; _fwb_out="$("$_fwb_chk" "$_RBT_BOARD" "$TARGET" 2>&1)" || _fwb_rc=$?   # a failing checker must not end the runner (a sourced lib sets -e)
  if [[ "$_fwb_rc" == 0 ]] && ! grep -q '^FAIL' <<<"$_fwb_out"; then
    _pass "FWB-00: ga-firewall enabled on ${_RBT_BOARD}, LAN limited to 22222/80/8123, add-on ports closed, uplinks default-deny ($(grep -c '^PASS' <<<"$_fwb_out") checks)"
  else
    _fail "FWB-00: host firewall wrong on ${_RBT_BOARD}: $(grep '^FAIL' <<<"$_fwb_out" | head -n 4 | tr '\n' ';')"
  fi
fi

echo ""
total=$((pass + fail + skip))
if (( ${#_RBT_BOARD_SKIPPED[@]} > 0 )); then
  echo "Board skips applied for ${_RBT_BOARD} (build_board_skips.tsv): ${_RBT_BOARD_SKIPPED[*]}"
fi
echo "=== Build tests: ${pass} passed, ${fail} failed, ${skip} skipped (${total} total) ==="
echo "{\"suite\":\"build\",\"pass\":${pass},\"fail\":${fail},\"skip\":${skip}}"
echo ""

exit $fail
