#!/usr/bin/env bash
set -euo pipefail

# Load local secrets if present (do not commit scripts/local.env)
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
LOCAL_ENV="${SCRIPT_DIR}/local.env"

if [[ -f "$LOCAL_ENV" ]]; then
  set -a
  # shellcheck source=/dev/null
  . "$LOCAL_ENV"
  set +a
  echo "Loaded local.env (ROOT_PW_HASH will be applied if set)."
else
  echo "No local.env found — ROOT_PW_HASH must come from the environment or the pre-flight refuses."
fi

# -----------------------------------------------------------------------------
# ga_build.sh — iHost Buildroot wrapper (container-safe)
#
# What it does:
#  1) Builds a board (--board, default ihost) from three Buildroot externals:
#     upstream HAOS 18.x, unmodified (haos/buildroot-external, GA patch set
#     applied by scripts/apply-haos-patches.sh), the board tree and the GA
#     layer (buildroot-external/, external GA_HAOS). Paths: scripts/lib/tree-paths.sh
#  2) Builds full system with Buildroot's Go toolchain untouched (avoids containerd mismatch)
#  3) Disables Buildroot netbird package (because NetBird v0.60.x requires Go >= 1.24.10)
#  4) Builds NetBird standalone with Go 1.24.10 (SHA256-verified) and injects it into O/target
#  5) Writes build timestamp to /etc/ga-build-id and /etc/os-release in target rootfs
#  6) Refuses to build unless ota/rel-ca.pem is the pinned OTA root (no auto-creation)
#  7) Re-finalizes target and rebuilds artifacts using 'all' (this tree has no 'images' target)
#  8) Renames output images with ga-build-id timestamp suffix (haos_ -> bos_)
#  9) Creates provisioning image (factory image with embedded .img.xz)
# 10) Archives build configurations for reproducibility (see below)
# 11) Archives Buildroot legal-info (licenses) for compliance
# 12) Generates Software Bill of Materials (SBOM)
# 13) Saves complete build log with timestamps
#
# Reproducibility Features:
#   - Go tarball SHA256 verification before extraction
#   - Container images pinned by digest (not just tag)
#   - All Git repositories pinned by commit SHA
#   - All package tarballs tracked with hashes
#   - Host environment recorded (GCC, Make, Bash versions)
#
# Output Artifacts (in ${OUT}/images/):
#   - bos_ihost-*.img.xz              Compressed disk image
#   - bos_ihost-*.raucb               RAUC update bundle
#   - bos_ihost-*_provisioning.img.xz Factory provisioning image
#   - sbom.json                        Software Bill of Materials
#   - build.log / build.log.xz         Complete build log
#   - configs/                         Build configuration archive:
#       - buildroot.config             Final Buildroot .config
#       - kernel.config                Final Linux kernel .config
#       - ga_ihost_full_defconfig      Original defconfig
#       - kernel-fragments/            Kernel config fragments
#       - device-tree/                 DTB files and DTS sources
#       - hardware-config-summary.txt  Hardware subsystem config extract
#       - uboot.config                 U-Boot bootloader config (if present)
#       - source-pins.json             Git SHAs and tarball hashes
#       - container-images.lock        Container digests lockfile
#       - container-images.lock.json   Container digests (JSON)
#       - MANIFEST.txt                 Archive manifest with checksums
#   - legal-info/                      License compliance archive:
#       - manifest.csv                 Package license manifest
#       - LICENSE-SUMMARY.txt          License summary
#       - legal-info-full.tar.xz       Complete legal-info archive
#
# Runtime Files (installed to target /etc/):
#   - /etc/ga-build-id                 Build timestamp
#   - /etc/os-release                  Extended with GA_BUILD_ID, GA_BUILD_TIMESTAMP
#   - /etc/ga-sbom.json                Software Bill of Materials
#   - /etc/ga-build/                   Build configs for runtime inspection
#       - source-pins.json
#       - hardware-config-summary.txt
#       - MANIFEST.txt
#       - LICENSE-SUMMARY.txt
#
# Usage:
#   ./scripts/ga_build.sh [--board <board>] [full|partial|kernel|update]
#                                              (default: --board ihost full)
#
# Modes (default: full):
#   full    - Clean build from scratch (rm -rf $OUT)
#   partial - Rebuild with linux-dirclean and hassio-dirclean
#   kernel  - Rebuild with linux-dirclean only
#   update  - Incremental build (reconfigure only)
#
# There is ONE build (ADR-0027 Amendment 1, D9) — no dev/prod choice. Every
# bake is signed with the one signing certificate under the one OTA root,
# requires ROOT_PW_HASH, and runs SBOM + CVE gate + keyring audit + build tests.
# A leftover `prod` argument is accepted and ignored with a deprecation banner;
# `dev`/`test` are refused. Parsing lives in scripts/lib/ga-build-args.sh.
#
# Environment Variables (override defaults):
#   BUILDROOT_DIR    - Path to Buildroot source (default: /build/haos/buildroot)
#   HAOS_EXT         - Upstream HAOS external (default: /build/haos/buildroot-external)
#   BR2EXT_IHOST     - Path to the board external tree (default: the --board's dir)
#   BR2EXT_NETBIRD   - Path to the GA layer (default: /build/buildroot-external)
#   OUT              - Output directory (default: /build/ga_output)
#   NETBIRD_TAG      - NetBird version tag (default: v0.80.0)
#   GA_BUILD_TIMESTAMP - Override build timestamp (default: auto-generated)
#   GA_SECRETS_DIR   - Read-only signing-material mount (default: /secrets)
#   GA_PROVISIONING  - Set to "true" to create provisioning image (default: false)
#
# -----------------------------------------------------------------------------

# Buildroot's host-tar configure refuses to run as root without this
export FORCE_UNSAFE_CONFIGURE=1

unset BR2_EXTERNAL

# Optional runtime overrides passed to every make invocation as command-line
# arguments. Command-line make-vars beat ANY makefile assignment (=, :=, ?=),
# so this is the bullet-proof way to inject staged-rollout values without
# editing source. Currently used for HASSIO_VERSION_URL — pointing the
# hassio package's stable.json fetch at a non-main branch (e.g.
# release/v1.X-rebuild) for canary/iteration builds without exposing that
# value to the fleet via main. See ga-ihost-docs/RELEASE-STRATEGY.md.
#
# Why command-line and not env-var alone:
#   `?=` in hassio.mk would also respect environment, BUT Buildroot's
#   recursive make + sub-makes can strip or shadow env-vars depending on
#   MAKEFLAGS state. Command-line args are the only level that always wins.
declare -a MAKE_OVERRIDES=()
[ -n "${HASSIO_VERSION_URL:-}" ] && MAKE_OVERRIDES+=("HASSIO_VERSION_URL=${HASSIO_VERSION_URL}")

# Parse arguments — one build mode (ADR-0027 D9). The parser refuses dev/test,
# ignores a leftover `prod` loudly, and unsets GA_ENV so nothing below can key
# a decision on it. See scripts/lib/ga-build-args.sh.
# shellcheck source=lib/ga-build-args.sh
. "${SCRIPT_DIR}/lib/ga-build-args.sh"
ga_parse_build_args "$@" || exit 1
# shellcheck source=lib/go-toolchain.sh
. "${SCRIPT_DIR}/lib/go-toolchain.sh"
# shellcheck source=lib/pkg-inputs.sh
. "${SCRIPT_DIR}/lib/pkg-inputs.sh"
# shellcheck source=lib/sha-sidecar.sh
. "${SCRIPT_DIR}/lib/sha-sidecar.sh"
# shellcheck source=lib/legal-info.sh
. "${SCRIPT_DIR}/lib/legal-info.sh"
echo "Building with MODE=$MODE (one build mode, ADR-0027 D9)"

# ---- Paths inside container (layout from scripts/lib/tree-paths.sh) ----
# The parser sourced the map and validated BOARD against it.
_GA_DEFCONFIG_REL="$(ga_board_var DEFCONFIG "$BOARD")" || { echo "FAIL: no defconfig mapped for board '$BOARD'" >&2; exit 1; }
DEFCONFIG="$(basename "$_GA_DEFCONFIG_REL")"
HAOS_DIR="${HAOS_DIR:-/build/${GA_HAOS_DIR}}"
BUILDROOT_DIR="${BUILDROOT_DIR:-${HAOS_DIR}/buildroot}"
HAOS_EXT="${HAOS_EXT:-${HAOS_DIR}/buildroot-external}"
BR2EXT_IHOST="${BR2EXT_IHOST:-/build/$(ga_board_var BOARD_DIR "$BOARD")}"
# The directory inside the board external that holds its `meta` file and its
# post-build.d/ hooks (iHost: board/sonoff/ihost, DSGW-210: board/dusun/dsgw210).
BOARD_BASE_DIR="${BOARD_BASE_DIR:-/build/$(ga_board_var BOARD_BASE "$BOARD")}"

# The container images a board declares it does NOT bake: GA_HASSIO_SKIP_IMAGES
# in its external.mk (patch 0131 reads the same variable). Empty for the iHost.
# Read from the file, not remembered here, so the inventory and the scans below
# cannot disagree with what the build actually baked.
board_skipped_images() {
  sed -n 's/^GA_HASSIO_SKIP_IMAGES[[:space:]]*=[[:space:]]*//p' "${BR2EXT_IHOST}/external.mk" 2>/dev/null \
    | head -n 1 | sed 's/[[:space:]]*#.*$//'
}
# core_tag_valid TAG CHANNEL RELEASE — the post-build Core tag rule. A pinned calver
# (YYYY.M.P[.N]) or the legacy `latest`. A `-dev` suffix is refused on every channel:
# the Supervisor rates it AwesomeVersion UNKNOWN and never starts the baked Core
# (Odoo #1985). channel/release stay in the signature for the callers.
core_tag_valid() {
  local tag="$1" channel="$2" release="$3"
  [[ "$tag" =~ -dev$ ]] && return 1
  [[ "$tag" =~ ^[0-9]+\.[0-9]+\.[0-9]+(\.[0-9]+)?$ ]] || [[ "$tag" == "latest" ]]
}
# board_skips KEY — true when the board declares it does not bake KEY.
board_skips() { case " $(board_skipped_images) " in *" $1 "*) return 0 ;; *) return 1 ;; esac; }
BR2EXT_NETBIRD="${BR2EXT_NETBIRD:-/build/${GA_LAYER_DIR}}"
# Order matters for external.mk evaluation: HAOS, then the board, then GA.
BR2_EXTERNAL_PATH="${HAOS_EXT}:${BR2EXT_IHOST}:${BR2EXT_NETBIRD}"

# Output dir (writable in container)
OUT="${OUT:-/build/ga_output}"
if [[ "$OUT" != /* ]]; then OUT="/build/${OUT}"; fi

# ---- NetBird version (built via Buildroot golang-package) ----
NETBIRD_TAG="${NETBIRD_TAG:-v0.80.0}"

# ---- Trust anchor and signing material ----
# One OTA root in the keyring, one signing certificate under it (ADR-0027 D9).
OTA_DIR="${OTA_DIR:-${BR2EXT_NETBIRD}/ota}"
REL_CA_PEM="${REL_CA_PEM:-${OTA_DIR}/rel-ca.pem}"
GA_SECRETS_DIR="${GA_SECRETS_DIR:-/secrets}"

echo "Using BOARD=$BOARD (defconfig $DEFCONFIG)"
echo "Using OUT=$OUT"
echo "Using BUILDROOT_DIR=$BUILDROOT_DIR"
echo "Using HAOS_EXT=$HAOS_EXT"
echo "Using BR2EXT_DIR=$BR2EXT_NETBIRD"
echo "Using BR2_EXTERNAL=$BR2_EXTERNAL_PATH"
echo "Using NETBIRD_TAG=$NETBIRD_TAG"
echo "Using OTA_DIR=$OTA_DIR"
echo "Using REL_CA_PEM=$REL_CA_PEM"
echo "Using GA_SECRETS_DIR=$GA_SECRETS_DIR"

# Sanity: if scripts/sync-components.sh exists, the host (= the LXC / VM
# that runs the docker build invocation) must have run it BEFORE entering
# the build container. We don't run it from here — the build container's
# minimal hassos:local image doesn't carry oras/yq, and adding them just
# for this would bloat the image. The wrapper that invokes ga_build.sh
# is expected to run sync first; we just verify the synced files are
# present.
if [ -f "${REPO_ROOT:-$(pwd)}/version.yaml" ]; then
  # components: section — FAIL-FAST if a pinned Tier-2 component is missing
  # from the overlay, or version-mismatched. Without this a forgotten
  # `sync-components.sh` after a pin change ships an image WITHOUT the
  # component yet still exits 0 — the exact silent no-op that hid
  # greenautarky_telemetry from BOSv1.2.21-rc15 (2026-07-07). Mirrors the
  # rootfs_overlays check below. See memory feedback_ga_build_sync_first.
  in_components_block=0
  while IFS= read -r line; do
    case "$line" in
      "components:"*) in_components_block=1; continue;;
      [a-z]*":"*)     in_components_block=0;;
    esac
    [ "$in_components_block" -eq 1 ] || continue
    case "$line" in
      "  "[a-z]*":"*)
        comp=$(echo "$line" | awk '{print $1}' | tr -d ':')
        pinned=$(echo "$line" | awk '{print $2}' | tr -d '"' | sed 's/[#].*//' | tr -d '[:space:]')
        { [ -z "$pinned" ] || [ "$pinned" = "null" ]; } && continue
        domain="${comp//-/_}"
        dest="${REPO_ROOT:-$(pwd)}/buildroot-external/rootfs-overlay/usr/share/ga/custom_components/${domain}"
        if [ ! -f "${dest}/manifest.json" ]; then
          echo "FAIL: component '${comp}' pinned to ${pinned} but ${dest} is missing — run scripts/sync-components.sh first" >&2
          PREFLIGHT_FAIL_COMPONENT=1
        else
          on_disk=$(grep -oE '"version":[[:space:]]*"[^"]*"' "${dest}/manifest.json" | head -1 | sed -E 's/.*"([^"]+)"$/\1/')
          if [ "$on_disk" != "$pinned" ]; then
            echo "FAIL: component '${comp}' manifest says ${on_disk} but version.yaml pins ${pinned} — run scripts/sync-components.sh" >&2
            PREFLIGHT_FAIL_COMPONENT=1
          else
            echo "Component check: ${comp}@${pinned} ✓"
          fi
        fi
        ;;
    esac
  done < "${REPO_ROOT:-$(pwd)}/version.yaml"
  if [ "${PREFLIGHT_FAIL_COMPONENT:-0}" -eq 1 ]; then
    echo "" >&2
    echo "ABORT: components: out of sync (see FAIL lines above). Fix:" >&2
    echo "  (host)  cd ${REPO_ROOT:-$(pwd)} && ./scripts/sync-components.sh" >&2
    echo "  then re-run ga_build.sh inside the container." >&2
    exit 1
  fi

  # components_<board>: blocks (Odoo #2187) — this board's pins synced into ITS
  # overlay, and no board component of any board in the shared overlay.
  # shellcheck source=lib/tree-paths.sh
  . "${SCRIPT_DIR}/lib/tree-paths.sh"
  # shellcheck source=lib/ga-components.sh
  . "${SCRIPT_DIR}/lib/ga-components.sh"
  if ! ga_board_components_preflight "${REPO_ROOT:-$(pwd)}" "${BOARD:-ihost}"; then
    echo "" >&2
    echo "ABORT: board components out of sync (see FAIL lines above). Fix:" >&2
    echo "  (host)  cd ${REPO_ROOT:-$(pwd)} && ./scripts/sync-components.sh" >&2
    exit 1
  fi

  # rootfs_overlays staleness check — fail fast if the on-disk synced
  # version doesn't match version.yaml. Without this, a forgotten
  # `sync-components.sh` ships an image with stale Tier-2 service files
  # but the build still exits 0 (see memory/feedback_ga_build_sync_first).
  marker_dir="${REPO_ROOT:-$(pwd)}/ga_output/.sync-markers"
  in_overlay_block=0
  while IFS= read -r line; do
    case "$line" in
      "rootfs_overlays:"*) in_overlay_block=1; continue;;
      [a-z]*":"*) in_overlay_block=0;;
    esac
    [ "$in_overlay_block" -eq 1 ] || continue
    case "$line" in
      "  "[a-z]*":"*)
        pkg=$(echo "$line" | awk '{print $1}' | tr -d ':')
        pinned=$(echo "$line" | awk '{print $2}' | tr -d '"' | sed 's/[#].*//' | tr -d '[:space:]')
        [ -z "$pinned" ] || [ "$pinned" = "null" ] && continue
        marker="${marker_dir}/${pkg}.synced-version"
        if [ ! -f "$marker" ]; then
          echo "FAIL: rootfs_overlay '${pkg}' pinned to ${pinned} but no sync marker — run scripts/sync-components.sh first" >&2
          PREFLIGHT_FAIL_OVERLAY=1
        else
          on_disk=$(cat "$marker")
          if [ "$on_disk" != "$pinned" ]; then
            echo "FAIL: rootfs_overlay '${pkg}' marker says ${on_disk} but version.yaml pins ${pinned} — run scripts/sync-components.sh" >&2
            PREFLIGHT_FAIL_OVERLAY=1
          else
            echo "Overlay check: ${pkg}@${pinned} ✓"
          fi
        fi
        ;;
    esac
  done < "${REPO_ROOT:-$(pwd)}/version.yaml"
  if [ "${PREFLIGHT_FAIL_OVERLAY:-0}" -eq 1 ]; then
    echo "" >&2
    echo "ABORT: rootfs_overlays out of sync. Fix:" >&2
    echo "  (host)  cd ${REPO_ROOT:-$(pwd)} && ./scripts/sync-components.sh" >&2
    echo "  then re-run ga_build.sh inside the container." >&2
    exit 1
  fi
fi

# ---- Sanity checks (fail fast) ----
echo "=== Pre-build validation ==="
PREFLIGHT_FAIL=0

[[ -d "$BUILDROOT_DIR" ]] || { echo "FAIL: BUILDROOT_DIR not found: $BUILDROOT_DIR (git submodule update --init --recursive ${GA_HAOS_DIR})" >&2; PREFLIGHT_FAIL=1; }
[[ -d "$HAOS_EXT" ]] || { echo "FAIL: HAOS_EXT not found: $HAOS_EXT" >&2; PREFLIGHT_FAIL=1; }
[[ -d "$BR2EXT_IHOST"  ]] || { echo "FAIL: BR2EXT_IHOST not found: $BR2EXT_IHOST" >&2; PREFLIGHT_FAIL=1; }
[[ -d "$BR2EXT_NETBIRD" ]] || { echo "FAIL: BR2EXT_NETBIRD not found: $BR2EXT_NETBIRD" >&2; PREFLIGHT_FAIL=1; }
[[ -f "$BR2EXT_IHOST/configs/${DEFCONFIG}" ]] || {
  echo "FAIL: Defconfig not found: $BR2EXT_IHOST/configs/${DEFCONFIG}" >&2; PREFLIGHT_FAIL=1;
}
[[ -f "${BUILDROOT_DIR}/utils/config" ]] || {
  echo "FAIL: Buildroot utils/config not found: ${BUILDROOT_DIR}/utils/config" >&2; PREFLIGHT_FAIL=1;
}

# Signing material for RAUC bundles: the one pair, from the read-only secrets
# mount and nowhere else (ADR-0027 D9). rauc.sh and hdd-image.sh read exactly
# these paths; asking here means a missing mount fails in seconds instead of
# after the rootfs build. The source checkout is deliberately NOT a fallback.
for _sign_file in cert.pem key.pem; do
  [[ -f "${GA_SECRETS_DIR}/${_sign_file}" ]] || {
    echo "FAIL: RAUC signing material ${GA_SECRETS_DIR}/${_sign_file} not found." >&2
    echo "      The build reads signing material from the read-only secrets mount" >&2
    echo "      only (docker run -v <secrets>:/secrets:ro). Mount it; do not copy" >&2
    echo "      keys into the source checkout." >&2
    PREFLIGHT_FAIL=1
  }
done

# The root password hash is required on every build (ADR-0027 D9). The post-build hooks
# refuse too, but only after the rootfs is built — fail here, in seconds.
if [[ -z "${ROOT_PW_HASH:-}" ]]; then
  echo "FAIL: ROOT_PW_HASH is not set — every image needs a root password hash." >&2
  echo "      Put it in scripts/local.env (gitignored) as ROOT_PW_HASH='\$6\$...'." >&2
  PREFLIGHT_FAIL=1
fi

# Secrets required for build
[[ -f "/build/secrets/wifi-install.psk" ]] || [[ -f "secrets/wifi-install.psk" ]] || {
  echo "WARN: secrets/wifi-install.psk not found — WiFi fallback will not work" >&2;
}
[[ -f "/build/secrets/openstick-wifi.key" ]] || [[ -f "secrets/openstick-wifi.key" ]] || {
  echo "WARN: secrets/openstick-wifi.key not found — OpenStick WiFi will not work" >&2;
}
# NetBird auto-register on first boot needs a reusable setup key from the
# NetBird admin panel. Without it every freshly-flashed device stays in
# `NeedsLogin` and never joins the mesh, so the post-build hook refuses — ask
# here, in seconds, with the same script in --check mode so the two cannot
# disagree.
#
# The hook lives in the GA layer (buildroot-external/scripts/post-build.d/), so
# every board runs it; a missing hook is a failure for every board.
GA_NB_KEY_HOOK="/build/${GA_LAYER_DIR}/scripts/post-build.d/88-netbird-setup-key.sh"
if ! bash "$GA_NB_KEY_HOOK" --check; then
  echo "FAIL: NetBird setup key missing or empty — see the line above." >&2
  PREFLIGHT_FAIL=1
fi

# haos/ must sit exactly on the commit this tree pins (a '+' in `git submodule
# status` is a moved checkout nobody committed), and so must its buildroot.
# Then the GA patch set goes on: scripts/apply-haos-patches.sh is the only
# way GA changes reach haos/, and it fails on a patch that does not apply and
# on any edit no patch explains.
_REPO="$(cd "${SCRIPT_DIR}/.." && pwd)"
# The container runs as root over a builder-owned mount: git refuses such a
# repository ("dubious ownership") unless it is a global safe.directory, and a
# refused status would read as "not pinned" here (see the provenance step for
# why only the global entry works).
for _sd in "$_REPO" "$HAOS_DIR" "$BUILDROOT_DIR"; do
  git config --global --add safe.directory "$_sd" 2>/dev/null || true
done
_haos_st="$(git -C "$_REPO" submodule status -- "${GA_HAOS_DIR}" 2>/dev/null | cut -c1)"
_br_st="$(git -C "$HAOS_DIR" submodule status -- buildroot 2>/dev/null | cut -c1)"
if [[ "$_haos_st" != " " || "$_br_st" != " " ]]; then
  echo "FAIL: ${GA_HAOS_DIR}/ (status '${_haos_st:-?}') or ${GA_HAOS_DIR}/buildroot (status '${_br_st:-?}') is not at the pinned commit." >&2
  echo "      Run: git submodule update --init --recursive ${GA_HAOS_DIR}" >&2
  PREFLIGHT_FAIL=1
elif ! "${SCRIPT_DIR}/apply-haos-patches.sh"; then
  echo "FAIL: the GA patch set does not apply to ${GA_HAOS_DIR}/ (see above)." >&2
  PREFLIGHT_FAIL=1
elif [[ "$BOARD" == ihost ]] && ! "${SCRIPT_DIR}/ihost/check-haos-patch-mirror.sh"; then
  PREFLIGHT_FAIL=1
elif [[ "$BOARD" == dsgw210 ]] && ! "${SCRIPT_DIR}/dsgw210/check-haos-patch-mirror.sh"; then
  PREFLIGHT_FAIL=1
fi

# Version suffix set (not empty for release builds). The OS version comes from
# upstream HAOS's meta with the GA patch set applied.
VERSION_SUFFIX_CHECK=$(grep 'VERSION_SUFFIX=' "$HAOS_EXT/meta" 2>/dev/null | cut -d'"' -f2)
if [[ -z "$VERSION_SUFFIX_CHECK" ]]; then
  echo "WARN: VERSION_SUFFIX is empty in meta — the build will use base version only" >&2
fi

# NetBird version consistency: NETBIRD_TAG (ga_build.sh) must match netbird.mk
# Read the declared upstream tag, NOT NETBIRD_VERSION: since Vuln-11 the
# latter is a bare commit SHA, and the old `sed 's|.*refs/tags/v||'` silently
# matched nothing, leaving the whole line as the "version" — every bake then
# failed this pre-flight (first seen on the rc36 train, 2026-07-28).
NB_MK_VERSION=$(grep '^NETBIRD_UPSTREAM_TAG' "$BR2EXT_NETBIRD/package/netbird/netbird.mk" 2>/dev/null \
  | sed 's/.*=[[:space:]]*v\?//' | tr -d '[:space:]')
NB_TAG_VERSION="${NETBIRD_TAG#v}"
if [[ -n "$NB_MK_VERSION" ]] && [[ "$NB_MK_VERSION" != "$NB_TAG_VERSION" ]]; then
  echo "FAIL: NetBird version mismatch — NETBIRD_TAG=$NB_TAG_VERSION but netbird.mk=$NB_MK_VERSION" >&2
  echo "  Update NETBIRD_TAG in ga_build.sh or NETBIRD_VERSION in netbird.mk" >&2
  PREFLIGHT_FAIL=1
fi

if [[ $PREFLIGHT_FAIL -ne 0 ]]; then
  echo "FATAL: Pre-build validation failed — fix errors above before building" >&2
  exit 1
fi
echo "Pre-build validation passed."
echo ""

# Refuse to build unless ota/rel-ca.pem is THE OTA root — the one whose
# fingerprint is pinned in scripts/verify-rauc-keyring.sh.
#
# rel-ca.pem is gitignored; a fresh builder has none. Auto-creating trust
# material is never the right recovery, and a wrong file here becomes the
# keyring of every device flashed from this image. The keyring audit catches it
# at the end of the build; this catches it before the build starts, using the
# same pinned constant (one definition, asked through --check-root).
#
# The dev/prod pair guards that used to live here (symlink, hardlink,
# byte-identity, pair selection) went with the dev CA (ADR-0027 D9): with one
# anchor there is no second one to keep apart. KEYRING-02 in the audit fails on
# ANY anchor beyond the pinned root, which covers what they covered.
require_base_ca() {
  if [[ ! -f "$REL_CA_PEM" ]]; then
    echo "ERROR: the OTA root CA $REL_CA_PEM is not there." >&2
    echo "       Place the production OTA root certificate (gitignored on purpose)." >&2
    exit 1
  fi
  if ! "${SCRIPT_DIR}/verify-rauc-keyring.sh" --check-root "$REL_CA_PEM"; then
    echo "ERROR: $REL_CA_PEM is not the pinned OTA root — refusing to build an image" >&2
    echo "       whose keyring would trust something else." >&2
    exit 1
  fi
  if [[ -e "${OTA_DIR}/dev-ca.pem" ]]; then
    echo "WARN: ${OTA_DIR}/dev-ca.pem still exists. Nothing reads it since ADR-0027 D9;" >&2
    echo "      archive it and delete it from the builder." >&2
  fi
  echo "OTA root CA: $REL_CA_PEM (matches the pinned fingerprint)"
}

# Global build timestamp (compact format for filenames, set once at script start)
GA_BUILD_TIMESTAMP="${GA_BUILD_TIMESTAMP:-$(date '+%Y%m%d%H%M%S')}"

# GA-side release identifier (e.g. "BOSv1.2.3"). Lands in /etc/ga-release
# and /etc/os-release at post-build time so devices have a clean operator-
# facing version distinct from the HAOS-internal OS_VERSION (16.3.1.x).
#
# Resolution order (first non-empty wins):
#   1. The GA_RELEASE env var, if explicitly set (CI overrides etc.).
#   2. The `gaos_release:` key in version.yaml at the repo root.
#   3. Empty — skips the /etc/ga-release write entirely.
#
# The version.yaml fallback exists because `docker run -e GA_RELEASE=…`
# is silently stripped by `sudo -H` in hassos:local's entrypoint. The
# env-var-only path lost the value (BOSv1.2.0 build #15 shipped without
# the stamp); reading from version.yaml inside the container removes the
# env-propagation fragility. Tracked in fleet_auto_update_audit_2026_06_01
# follow-up.
GA_RELEASE_SOURCE=""
# Per-board marker: ihost keeps `gaos_release:`, any other board reads
# `gaos_release_<board>:` (one branch, two boards, two release labels).
GA_RELEASE_KEY="gaos_release"
[[ "${BOARD:-ihost}" == ihost ]] || GA_RELEASE_KEY="gaos_release_${BOARD}"
GA_RELEASE_FROM_YAML="$(sed -nE "s/^${GA_RELEASE_KEY}:[[:space:]]*\"?([^\"#[:space:]]+)\"?.*\$/\\1/p" \
                       "${SCRIPT_DIR}/../version.yaml" 2>/dev/null | head -1)"
if [[ -n "${GA_RELEASE:-}" ]]; then
  GA_RELEASE_SOURCE="env"
  # Mismatch detection: if BOTH env and version.yaml are set but differ,
  # the operator likely forgot to bump version.yaml. We pick env (= explicit
  # operator intent) but warn loudly so a stale yaml doesn't go unnoticed.
  if [[ -n "${GA_RELEASE_FROM_YAML}" && "${GA_RELEASE}" != "${GA_RELEASE_FROM_YAML}" ]]; then
    echo ""
    echo "===================================================="
    echo "  WARN: GA_RELEASE env ($GA_RELEASE) differs from"
    echo "        version.yaml's gaos_release ($GA_RELEASE_FROM_YAML)."
    echo ""
    echo "        Using env value. Bump version.yaml to match"
    echo "        if this is a real release (= avoid drift on"
    echo "        future builds that don't pass env)."
    echo "===================================================="
    echo ""
  fi
else
  GA_RELEASE="$GA_RELEASE_FROM_YAML"
  GA_RELEASE_SOURCE="version.yaml"
fi

# Fail-fast: empty GA_RELEASE means /etc/ga-release will be silently absent
# on the produced image — which then poisons the release-aware OTA cascade.
# Bake-time abort > runtime mystery.
if [[ -z "${GA_RELEASE}" ]]; then
  echo ""
  echo "===================================================="
  echo "  ERROR: GA_RELEASE could not be resolved."
  echo ""
  echo "    - env var GA_RELEASE: unset (or stripped by sudo -H"
  echo "      in hassos:local entrypoint — known limitation)"
  echo "    - version.yaml gaos_release: empty or missing"
  echo ""
  echo "    Fix: bump version.yaml's gaos_release: line to the"
  echo "    target release label (e.g. BOSv1.2.21-rc2), commit,"
  echo "    then re-run the build. See scripts/release.sh."
  echo "===================================================="
  exit 1
fi

# Loud resolution banner — operator MUST see what's about to land in
# /etc/ga-release before waiting 50 min for the build to finish.
echo ""
echo "===================================================="
echo "  GA_RELEASE resolution:"
echo "    value:  $GA_RELEASE"
echo "    source: $GA_RELEASE_SOURCE"
echo "===================================================="
echo ""

export GA_BUILD_TIMESTAMP GA_RELEASE

# ADR-0019 step 2: a BOSv1.4.0+ image needs the user CA and the break-glass
# PUBLIC keys from the secrets mount. The post-build hook refuses without them
# too, but only after the rootfs is built — ask here, in seconds. Below the cut
# this is a no-op. Same script, --check mode, so the two cannot disagree.
GA_SSH_CERT_HOOK="/build/${GA_LAYER_DIR}/scripts/post-build.d/87-ssh-cert-plane.sh"
if [[ ! -x "$GA_SSH_CERT_HOOK" ]]; then
  echo "FAIL: SSH certificate-plane hook missing or not executable: ${GA_SSH_CERT_HOOK##*/build/}" >&2
  exit 1
fi
GA_SECRETS_DIR="$GA_SECRETS_DIR" "$GA_SSH_CERT_HOOK" --check "$GA_RELEASE" || {
  echo "FAIL: $GA_RELEASE is on the SSH certificate plane (ADR-0019) but its keys are not in ${GA_SECRETS_DIR}/ssh/." >&2
  echo "      Put ga_user_ca.pub + ga_breakglass.pub there (key ceremony runbook) and re-run." >&2
  exit 1
}

assert_ga_release_stamped() {
  # Post-bake guard: confirm /etc/ga-release in the produced rootfs matches
  # the resolved GA_RELEASE. Catches:
  #   - silent env-var stripping (= would have caught the BOSv1.2.21-rc2
  #     bake1 incident where env passed `BOSv1.2.21-rc2` but version.yaml
  #     still said `BOSv1.2.20-rc1` → image went out with the older label
  #     stamped, requiring a full rebake)
  #   - any future codepath that writes /etc/ga-release from a different
  #     variable than $GA_RELEASE without updating both spots
  # Runs after rebuild_artifacts so the build is "done" and we have the
  # final rootfs in target/. If this fails we abort before producing the
  # provisioning image / SBOM / archives (= those are mid-stream cost only).
  local stamped
  stamped="$(cat "${OUT}/target/etc/ga-release" 2>/dev/null || true)"
  if [[ -z "$stamped" ]]; then
    echo ""
    echo "===================================================="
    echo "  ERROR: post-bake assertion failed."
    echo "    /etc/ga-release is empty/missing in built rootfs."
    echo "    Expected: ${GA_RELEASE:-<unset>}"
    echo "===================================================="
    exit 1
  fi
  if [[ "$stamped" != "$GA_RELEASE" ]]; then
    echo ""
    echo "===================================================="
    echo "  ERROR: post-bake assertion failed."
    echo "    /etc/ga-release in built rootfs differs from resolved GA_RELEASE."
    echo "    In rootfs:  '$stamped'"
    echo "    Resolved:   '$GA_RELEASE'"
    echo ""
    echo "    Stop NOW — do not ship this image. The on-device"
    echo "    release-aware OTA cascade compares /etc/ga-release"
    echo "    to target_ga_release; a mismatch breaks the no-op"
    echo "    detection on subsequent updates."
    echo "===================================================="
    exit 1
  fi
  echo ""
  echo "  ✓ Post-bake assertion: /etc/ga-release = '$stamped' (matches resolved GA_RELEASE)"
  echo ""
}

write_build_id_into_target() {
  local ts_human
  ts_human="$(date '+%F %T')"  # Human-readable local time for /etc/ga-build-id
  mkdir -p "${OUT}/target/etc"
  printf '%s\n' "$ts_human" > "${OUT}/target/etc/ga-build-id"
  echo "Wrote build id: $ts_human -> ${OUT}/target/etc/ga-build-id"

  # Stamp GA-side release identifier (e.g. "BOSv1.2.0") into /etc/ga-release
  # AND append GA_RELEASE="…" to /etc/os-release. Done here (post-buildroot,
  # in the parent ga_build.sh shell) rather than in
  # buildroot-external/scripts/post-build.sh because Buildroot's
  # BR2_ROOTFS_POST_BUILD_SCRIPT invocation drops the GA_RELEASE env var
  # while preserving GA_BUILD_TIMESTAMP (observed BOSv1.2.0 build #8 — the
  # post-build.sh code IS the same shape; only GA_RELEASE goes missing).
  # write_build_id_into_target() runs at line ~1855 with the full env, so
  # /etc/ga-release reliably lands here.
  if [[ -n "${GA_RELEASE:-}" ]]; then
    printf '%s\n' "$GA_RELEASE" > "${OUT}/target/etc/ga-release"
    chmod 0644 "${OUT}/target/etc/ga-release"
    echo "Wrote GA release: $GA_RELEASE -> ${OUT}/target/etc/ga-release"
    local os_release="${OUT}/target/etc/os-release"
    local usr_os_release="${OUT}/target/usr/lib/os-release"
    for f in "$os_release" "$usr_os_release"; do
      if [[ -f "$f" ]]; then
        sed -i '/^GA_RELEASE=/d' "$f"
        printf 'GA_RELEASE="%s"\n' "$GA_RELEASE" >> "$f"
      fi
    done
    echo "Appended GA_RELEASE=\"$GA_RELEASE\" to /etc/os-release + /usr/lib/os-release"
  else
    echo "GA_RELEASE not set — skipping /etc/ga-release write (set GA_RELEASE env to enable)"
  fi

  # Stamp environment config into /etc/ga-env.conf
  #
  # GA_ENV here is a RUNTIME label read by telemetry (the `env` tag) and by
  # ga-enroll's bridge, not a build selector. Since ADR-0027 D9 there is one
  # build, so the baked value is the constant every bake since 2026-08-31
  # stamped. D10 replaces the label with fleet_env; until then it stays so
  # dashboards and add-ons keep working. /mnt/data/ga-env.conf still overrides.
  local ga_env_conf="${OUT}/target/etc/ga-env.conf"
  local env_val="prod"
  local log_level="warning"
  local telemetry="minimal"
  cat > "$ga_env_conf" <<ENVEOF
# GreenAutarky environment configuration
# Baked at build time — override at runtime via /mnt/data/ga-env.conf
#
# Values:
#   GA_ENV:        dev | prod
#   GA_LOG_LEVEL:  debug | info | warning
#   GA_TELEMETRY:  verbose | minimal | off

GA_ENV=${env_val}
GA_LOG_LEVEL=${log_level}
GA_TELEMETRY=${telemetry}
ENVEOF
  echo "Stamped GA_ENV=${env_val} (log=${log_level}, telemetry=${telemetry}) -> $ga_env_conf"

}

# Stamp GA build info into /etc/os-release (DEFINED but NEVER CALLED — kept
# for reference; the actual stamping happens in
# buildroot-external/scripts/post-build.sh via BR2_ROOTFS_POST_BUILD_SCRIPT,
# which DOES see the exported GA_BUILD_TIMESTAMP / GA_RELEASE env vars).
stamp_os_release() {
  local os_release="${OUT}/target/etc/os-release"
  local ts_human
  ts_human="$(date '+%F %T')"
  local env_val="prod"   # runtime label, constant since ADR-0027 D9

  if [[ -f "$os_release" ]]; then
    # Remove any previous GA entries to avoid duplicates on rebuilds
    sed -i '/^GA_BUILD_ID=/d; /^GA_BUILD_TIMESTAMP=/d; /^GA_ENV=/d' "$os_release"
    # Append new build info
    printf 'GA_BUILD_ID="%s (%s)"\n' "$ts_human" "$env_val" >> "$os_release"
    printf 'GA_BUILD_TIMESTAMP="%s"\n' "$GA_BUILD_TIMESTAMP" >> "$os_release"
    printf 'GA_ENV="%s"\n' "$env_val" >> "$os_release"
    echo "Stamped GA build info into: $os_release"
  else
    echo "WARN: $os_release not found, skipping os-release stamp"
  fi
}



# -----------------------------------------------------------------------------
# Frontend version resolution — reads Docker image labels from the core tar
# -----------------------------------------------------------------------------

# Reads org.greenautarky.frontend-* labels from the HA Core image tarball that
# the hassio Buildroot package downloads.  Call this after the main build.
# Sets (and exports) GA_FRONTEND_PYVERSION, GA_FRONTEND_SHA, GA_FRONTEND_VERSION.
resolve_frontend_version() {
  GA_FRONTEND_PYVERSION="unknown"
  GA_FRONTEND_SHA="unknown"
  GA_FRONTEND_VERSION="unknown"

  local images_dir
  images_dir="$(ls -d "${OUT}/build/hassio-"*/images 2>/dev/null | head -n 1 || true)"
  if [[ -z "$images_dir" ]]; then
    echo "  [fe-version] hassio images dir not found — skipping"
    return
  fi

  # Core image tar contains "homeassistant" and ends in .tar
  local core_tar
  core_tar="$(find "$images_dir" -maxdepth 1 -name "*homeassistant*.tar" 2>/dev/null | head -n 1 || true)"
  if [[ -z "$core_tar" ]]; then
    echo "  [fe-version] core image tar not found in $images_dir — skipping"
    return
  fi

  echo "  [fe-version] reading labels from: $(basename "$core_tar")"

  if ! command -v jq &>/dev/null; then
    echo "  [fe-version] jq not available — skipping"
    return
  fi

  # OCI image layout: manifest.json → config blob path → config.Labels
  local config_path
  config_path=$(tar -xOf "$core_tar" manifest.json 2>/dev/null \
    | jq -r '.[0].Config // empty' || true)
  if [[ -z "$config_path" ]]; then
    echo "  [fe-version] could not parse manifest.json from image tar — skipping"
    return
  fi

  local labels
  labels=$(tar -xOf "$core_tar" "$config_path" 2>/dev/null \
    | jq '.config.Labels // {}' || true)
  if [[ -z "$labels" || "$labels" == "null" ]]; then
    echo "  [fe-version] no labels in image config — skipping"
    return
  fi

  GA_FRONTEND_PYVERSION=$(echo "$labels" | jq -r '."org.greenautarky.frontend-pyversion" // "unknown"')
  GA_FRONTEND_SHA=$(echo "$labels"       | jq -r '."org.greenautarky.frontend-sha"       // "unknown"')
  GA_FRONTEND_VERSION=$(echo "$labels"   | jq -r '."org.greenautarky.frontend-version"   // "unknown"')

  echo "  [fe-version] pyversion: ${GA_FRONTEND_PYVERSION}"
  echo "  [fe-version] version:   ${GA_FRONTEND_VERSION}"
  echo "  [fe-version] sha:       ${GA_FRONTEND_SHA}"

  export GA_FRONTEND_PYVERSION GA_FRONTEND_SHA GA_FRONTEND_VERSION
}

# Write /etc/ga-frontend-version into the target rootfs.
# Readable at runtime via: cat /etc/ga-frontend-version
stamp_frontend_version_into_target() {
  if [[ "${GA_FRONTEND_PYVERSION:-unknown}" == "unknown" ]]; then
    echo "WARN: frontend version unknown — /etc/ga-frontend-version not written"
    return
  fi
  mkdir -p "${OUT}/target/etc"
  cat > "${OUT}/target/etc/ga-frontend-version" <<FEVEOF
# HA Core frontend version — written at OS build time
# Source: org.greenautarky.* labels in the core Docker image
GA_FRONTEND_PYVERSION=${GA_FRONTEND_PYVERSION}
GA_FRONTEND_VERSION=${GA_FRONTEND_VERSION}
GA_FRONTEND_SHA=${GA_FRONTEND_SHA}
FEVEOF
  echo "Stamped frontend version: ${GA_FRONTEND_PYVERSION} -> ${OUT}/target/etc/ga-frontend-version"
}

verify_outputs() {
  echo "=== Verify: Build outputs ==="

  echo "[1] Kernel config effective BT setting:"
  local kcfg
  kcfg="$(ls -d "${OUT}"/build/linux-*/.config 2>/dev/null | head -n 1 || true)"
  echo "Kernel .config: ${kcfg:-<not found>}"
  if [[ -n "${kcfg:-}" && -f "$kcfg" ]]; then
    grep -n -E '^(# )?CONFIG_BT' "$kcfg" || true
  fi

  echo
  echo "[2] Newest image artifacts:"
  find "${OUT}/images" -type f -printf '%T@ %p\n' 2>/dev/null | sort -nr | head -n 20 || true

  echo
  echo "[3] Hash key boot artifacts (if present):"
  for f in \
    "${OUT}/images/boot/linux" \
    "${OUT}/images/boot/zImage" \
    "${OUT}/images/boot/Image" \
    "${OUT}"/images/boot/*.dtb
  do
    [[ -f "$f" ]] && sha256sum "$f"
  done

  echo
  echo "[4] Rootfs build-id (in target tree):"
  [[ -f "${OUT}/target/etc/ga-build-id" ]] && cat "${OUT}/target/etc/ga-build-id" || true

  echo "=== Verify: done ==="
}

# Post-build integrity checks — runs after successful build, fails the build if critical issues found
verify_build_integrity() {
  echo ""
  echo "=== Post-build integrity checks ==="
  local pass=0 fail=0 warn=0

  _check_pass() { echo "  PASS  $1"; pass=$((pass+1)); }
  _check_fail() { echo "  FAIL  $1"; fail=$((fail+1)); }
  _check_warn() { echo "  WARN  $1"; warn=$((warn+1)); }

  # --- 1) Output images exist ---
  local img_xz
  img_xz="$(ls "${OUT}/images/"*".img.xz" 2>/dev/null | head -1)"
  if [[ -n "$img_xz" ]]; then
    local sz_mb
    sz_mb="$(du -m "$img_xz" | cut -f1)"
    _check_pass "Disk image exists (${sz_mb}MB)"
    # Sanity: image should be between 200MB and 2GB
    if (( sz_mb < 200 || sz_mb > 2048 )); then
      _check_warn "Image size ${sz_mb}MB outside expected range (200-2048MB)"
    fi
  else
    _check_fail "No .img.xz found in ${OUT}/images/"
  fi

  local raucb
  raucb="$(ls "${OUT}/images/"*".raucb" 2>/dev/null | head -1)"
  [[ -n "$raucb" ]] && _check_pass "RAUC bundle exists" || _check_fail "No .raucb found"

  # --- 2) NetBird binary ---
  # Cross-built ARM binary cannot be executed on amd64 host (Exec format
  # error). Search the binary directly for the embedded version constant —
  # Go links the `-X version.version=` string into the binary's data.
  # NB: do NOT pipe through `strings` — on an ELF object file GNU strings
  # defaults to scanning only loadable sections and can miss the Go version
  # string (observed false-negative on the build container's binutils).
  # `grep -a` reads the whole file as text: deterministic, no section logic.
  # Substring match (-F) is robust; false-positive risk for `X.Y.Z` in a
  # ~30MB binary is effectively zero.
  local nb="${OUT}/target/usr/bin/netbird"
  if [[ -x "$nb" ]]; then
    local nb_expected="${NETBIRD_TAG#v}"
    if grep -qaF "$nb_expected" "$nb" 2>/dev/null; then
      _check_pass "NetBird binary embeds version $nb_expected"
    else
      _check_fail "NetBird version $nb_expected not found in binary"
    fi
  else
    _check_fail "NetBird binary not found at $nb"
  fi

  # --- 3) Key systemd services enabled ---
  local svc_dir="${OUT}/target/etc/systemd/system"
  for svc in netbird.service; do
    if [[ -L "${svc_dir}/multi-user.target.wants/${svc}" ]] || [[ -f "${svc_dir}/multi-user.target.wants/${svc}" ]]; then
      _check_pass "Service enabled: $svc"
    else
      _check_fail "Service NOT enabled: $svc"
    fi
  done

  # --- 4) GA build ID stamped ---
  if [[ -f "${OUT}/target/etc/ga-build-id" ]]; then
    _check_pass "Build ID stamped: $(cat "${OUT}/target/etc/ga-build-id")"
  else
    _check_fail "ga-build-id not found"
  fi

  # --- 5) GA env config ---
  if [[ -f "${OUT}/target/etc/ga-env.conf" ]]; then
    local env_val
    env_val="$(grep '^GA_ENV=' "${OUT}/target/etc/ga-env.conf" | cut -d= -f2)"
    _check_pass "GA_ENV stamped: $env_val"
  else
    _check_fail "ga-env.conf not found"
  fi

  # --- 6) Data partition: check container images were loaded ---
  local hassio_dir="${OUT}/build/hassio-1.0.0"
  local version_json="${hassio_dir}/version.json"
  if [[ -f "$version_json" ]]; then
    # Check core image references greenautarky
    if grep -q "greenautarky" "$version_json"; then
      _check_pass "version.json references greenautarky core image"
    else
      _check_fail "version.json does NOT reference greenautarky"
    fi
    # Check core version is a pinned semver-ish tag (per-release strategy
    # since 2026-05-05 — no more rolling `latest`). Accept anything that
    # looks like `YYYY.MM.PATCH[.SUFFIX]` or `latest` (back-compat).
    local core_ver
    core_ver="$(jq -r '.core // "unknown"' "$version_json" 2>/dev/null)"
    if board_skips core; then
      # The board declares (external.mk) that it bakes no Core image, so the
      # version.json core entry is a placeholder and there is no tag to judge.
      _check_pass "Core image tag: not checked, board '${BOARD}' bakes no Core image (GA_HASSIO_SKIP_IMAGES)"
    elif core_tag_valid "$core_ver" "$(jq -r '.channel // ""' "$version_json" 2>/dev/null)" "$GA_RELEASE"; then
      _check_pass "Core image tag: $core_ver"
    else
      _check_fail "Core image tag invalid: '$core_ver' (expected a pinned CalVer YYYY.M.P[.N] or 'latest'; a -dev suffix is not CalVer for the Supervisor, Odoo #1985)"
    fi
  else
    _check_warn "version.json not found (normal for non-full builds)"
  fi

  # --- 7) Data partition size ---
  local data_img="${OUT}/images/data.ext4"
  if [[ -f "$data_img" ]]; then
    local data_sz_mb
    data_sz_mb="$(du -m "$data_img" | cut -f1)"
    _check_pass "Data partition: ${data_sz_mb}MB"
  fi

  # --- 8) os-release has GA fields ---
  local os_rel="${OUT}/target/etc/os-release"
  if [[ -f "$os_rel" ]] && grep -q "GA_BUILD_ID" "$os_rel"; then
    _check_pass "os-release has GA_BUILD_ID"
  else
    _check_warn "os-release missing GA_BUILD_ID"
  fi

  # --- 9) Frontend version resolved from core image labels ---
  if [[ "${GA_FRONTEND_PYVERSION:-unknown}" != "unknown" ]]; then
    _check_pass "Frontend version resolved: ${GA_FRONTEND_PYVERSION} (${GA_FRONTEND_VERSION})"
  else
    _check_warn "Frontend version not resolved (core image labels unavailable)"
  fi

  # --- Summary ---
  echo ""
  echo "  Results: $pass passed, $fail failed, $warn warnings"
  echo "=== Post-build integrity checks done ==="

  if (( fail > 0 )); then
    echo ""
    echo "ERROR: $fail integrity check(s) FAILED — review above output"
    return 1
  fi
}

rebuild_artifacts() {
  # Your tree has no 'images' target; use 'all' after target-finalize
  # Note: post-build.sh (called by target-finalize) writes os-release including
  # GA_BUILD_ID via GA_BUILD_TIMESTAMP exported by ga_build.sh (GA_ENV is a constant label)
  make -C "$BUILDROOT_DIR" O="$OUT" BR2_EXTERNAL="$BR2_EXTERNAL_PATH" "${MAKE_OVERRIDES[@]}" target-finalize
  make -C "$BUILDROOT_DIR" O="$OUT" BR2_EXTERNAL="$BR2_EXTERNAL_PATH" "${MAKE_OVERRIDES[@]}" -j"$(nproc)" all
}

# -----------------------------------------------------------------------------
# Archive build configurations and pin all sources
# -----------------------------------------------------------------------------

archive_build_configs() {
  echo "=== Archiving build configurations and source pinning ==="

  local cfg_dir="${OUT}/images/configs"
  local pins_file="${cfg_dir}/source-pins.json"
  rm -rf "$cfg_dir"
  mkdir -p "$cfg_dir"

  # -------------------------------------------------------------------------
  # 1) Buildroot configurations
  # -------------------------------------------------------------------------
  echo "[1/8] Archiving Buildroot configs..."

  # Final .config (resolved)
  if [[ -f "${OUT}/.config" ]]; then
    cp -v "${OUT}/.config" "${cfg_dir}/buildroot.config"
  fi

  # Original defconfig from external tree
  local defconfig_src="${BR2EXT_IHOST}/configs/${DEFCONFIG}"
  if [[ -f "$defconfig_src" ]]; then
    cp -v "$defconfig_src" "${cfg_dir}/${DEFCONFIG}"
  fi

  # -------------------------------------------------------------------------
  # 2) Kernel configurations
  # -------------------------------------------------------------------------
  echo "[2/8] Archiving Kernel configs..."

  # Final kernel .config
  local kernel_config
  kernel_config="$(ls -d "${OUT}"/build/linux-*/.config 2>/dev/null | head -n 1 || true)"
  if [[ -n "$kernel_config" && -f "$kernel_config" ]]; then
    cp -v "$kernel_config" "${cfg_dir}/kernel.config"
  fi

  # Kernel config fragments from external trees
  mkdir -p "${cfg_dir}/kernel-fragments"
  for ext_dir in "$HAOS_EXT" "$BR2EXT_IHOST" "$BR2EXT_NETBIRD"; do
    if [[ -d "${ext_dir}/board" ]]; then
      find "${ext_dir}/board" -name "linux*.config" -o -name "*.config.fragment" 2>/dev/null | while read -r frag; do
        local rel_path="${frag#${ext_dir}/}"
        local dest_dir="${cfg_dir}/kernel-fragments/$(dirname "$rel_path")"
        mkdir -p "$dest_dir"
        cp -v "$frag" "$dest_dir/"
      done
    fi
  done

  # Kernel defconfig if referenced
  local kernel_defconfig
  kernel_defconfig="$(grep -E '^BR2_LINUX_KERNEL_DEFCONFIG=' "${OUT}/.config" 2>/dev/null | cut -d'"' -f2 || true)"
  if [[ -n "$kernel_defconfig" ]]; then
    echo "Kernel defconfig: $kernel_defconfig" > "${cfg_dir}/kernel-defconfig-name.txt"
  fi

  # -------------------------------------------------------------------------
  # 3) Device Tree Sources
  # -------------------------------------------------------------------------
  echo "[3/8] Archiving Device Tree files..."

  mkdir -p "${cfg_dir}/device-tree"

  # Copy DTB files with hashes
  for dtb in "${OUT}"/images/boot/*.dtb "${OUT}"/images/*.dtb; do
    if [[ -f "$dtb" ]]; then
      cp -v "$dtb" "${cfg_dir}/device-tree/"
      sha256sum "$dtb" >> "${cfg_dir}/device-tree/dtb-checksums.sha256"
    fi
  done

  # Find and copy DTS sources from kernel build
  local linux_dir
  linux_dir="$(ls -d "${OUT}"/build/linux-* 2>/dev/null | head -n 1 || true)"
  if [[ -n "$linux_dir" && -d "$linux_dir" ]]; then
    # Look for ihost/sonoff DTS files
    find "$linux_dir/arch/arm/boot/dts" -name "*ihost*" -o -name "*sonoff*" 2>/dev/null | while read -r dts; do
      cp -v "$dts" "${cfg_dir}/device-tree/" 2>/dev/null || true
    done
    # Also check external tree for custom DTS
    for ext_dir in "$HAOS_EXT" "$BR2EXT_IHOST" "$BR2EXT_NETBIRD"; do
      find "$ext_dir" -name "*.dts" -o -name "*.dtsi" 2>/dev/null | while read -r dts; do
        local base
        base="$(basename "$dts")"
        cp -v "$dts" "${cfg_dir}/device-tree/${base}" 2>/dev/null || true
      done
    done
  fi

  # -------------------------------------------------------------------------
  # 4) Hardware configuration summary (CPU freq, WiFi, BT, USB, etc.)
  # -------------------------------------------------------------------------
  echo "[4/8] Generating hardware configuration summary..."

  local hw_summary="${cfg_dir}/hardware-config-summary.txt"
  local kernel_cfg="${cfg_dir}/kernel.config"

  {
    echo "=========================================="
    echo "Hardware Configuration Summary"
    echo "=========================================="
    echo "Build ID: ${GA_BUILD_TIMESTAMP}"
    echo "Generated: $(date '+%Y-%m-%d %H:%M:%S')"
    echo ""

    if [[ -f "$kernel_cfg" ]]; then
      echo "=== CPU / Power Management ==="
      { grep -E '^CONFIG_(CPU_FREQ|CPU_IDLE|ARM_|ROCKCHIP_|THERMAL|DEVFREQ)' "$kernel_cfg" 2>/dev/null || true; } | sort || echo "  (none found)"
      echo ""

      echo "=== WiFi / Wireless (cfg80211/mac80211) ==="
      { grep -E '^CONFIG_(CFG80211|MAC80211|WLAN|WIRELESS|NL80211|RFKILL)' "$kernel_cfg" 2>/dev/null || true; } | sort || echo "  (none found)"
      echo ""

      echo "=== WiFi Drivers ==="
      { grep -E '^CONFIG_(RTL|REALTEK|ATH|BRCM|MWIFIEX|MT7|MEDIATEK|SSV|ESP).*=' "$kernel_cfg" 2>/dev/null | { grep -iE 'wifi|wlan|80211|wireless' || true; } || \
      grep -E '^CONFIG_(RTL8|RTW8|WLAN_VENDOR)' "$kernel_cfg" 2>/dev/null || true; } | sort || echo "  (none found)"
      echo ""

      echo "=== Bluetooth ==="
      { grep -E '^CONFIG_(BT_|BT=|RFKILL)' "$kernel_cfg" 2>/dev/null || true; } | sort || echo "  (none found)"
      echo ""

      echo "=== USB ==="
      { grep -E '^CONFIG_(USB_OHCI|USB_EHCI|USB_XHCI|USB_DWC|USB_STORAGE|USB_SERIAL|USB_NET)' "$kernel_cfg" 2>/dev/null || true; } | sort || echo "  (none found)"
      echo ""

      echo "=== Storage (MMC/SD/eMMC) ==="
      { grep -E '^CONFIG_(MMC|SD_|SDIO)' "$kernel_cfg" 2>/dev/null || true; } | sort || echo "  (none found)"
      echo ""

      echo "=== Network (Ethernet) ==="
      { grep -E '^CONFIG_(NET_VENDOR|STMMAC|GMAC|ETH)' "$kernel_cfg" 2>/dev/null || true; } | head -30 | sort || echo "  (none found)"
      echo ""

      echo "=== I2C / SPI / GPIO ==="
      { grep -E '^CONFIG_(I2C_|SPI_|GPIO_|PINCTRL_).*=y' "$kernel_cfg" 2>/dev/null || true; } | head -30 | sort || echo "  (none found)"
      echo ""

      echo "=== Audio (ALSA/ASoC) ==="
      { grep -E '^CONFIG_(SND_SOC|SND_.*ROCKCHIP|AUDIO)' "$kernel_cfg" 2>/dev/null || true; } | sort || echo "  (none found)"
      echo ""

      echo "=== Video / Display / GPU ==="
      { grep -E '^CONFIG_(DRM_|FB_|VIDEO_|MALI|PANFROST|LIMA)' "$kernel_cfg" 2>/dev/null || true; } | head -30 | sort || echo "  (none found)"
      echo ""

      echo "=== Crypto / Security ==="
      { grep -E '^CONFIG_(CRYPTO_DEV|ROCKCHIP_CRYPTO|HW_RANDOM|TRUSTED|SECURITY)' "$kernel_cfg" 2>/dev/null || true; } | sort || echo "  (none found)"
      echo ""

      echo "=== Watchdog ==="
      { grep -E '^CONFIG_.*WATCHDOG' "$kernel_cfg" 2>/dev/null || true; } | sort || echo "  (none found)"
      echo ""

      echo "=== Kernel Version & Architecture ==="
      { grep -E '^CONFIG_(LOCALVERSION|ARM_|ARCH_|MACH_|SOC_)' "$kernel_cfg" 2>/dev/null || true; } | head -20 | sort || echo "  (none found)"
    else
      echo "(kernel.config not found - cannot extract hardware config)"
    fi

    echo ""
    echo "=== U-Boot Configuration ==="
    local uboot_cfg
    uboot_cfg="$(ls -d "${OUT}"/build/uboot-*/.config 2>/dev/null | head -n 1 || true)"
    if [[ -f "$uboot_cfg" ]]; then
      echo "U-Boot .config found: $uboot_cfg"
      echo ""
      echo "Key U-Boot settings:"
      grep -E '^CONFIG_(BOOTDELAY|BOOTCOMMAND|DEFAULT_FDT|SYS_BOARD|SYS_SOC|SPL|ENV_)' "$uboot_cfg" 2>/dev/null | head -20 || true
      # Also copy U-Boot config
      cp -v "$uboot_cfg" "${cfg_dir}/uboot.config" 2>/dev/null || true
    else
      echo "(U-Boot .config not found)"
    fi

    echo ""
    echo "=== Firmware Files (in target) ==="
    if [[ -d "${OUT}/target/lib/firmware" ]]; then
      echo "Firmware directory contents:"
      # Use subshell to isolate pipefail issues with head closing pipe early
      ( find "${OUT}/target/lib/firmware" -type f 2>/dev/null || true ) | head -50 | while read -r fw; do
        local fw_name="${fw#${OUT}/target}"
        local fw_size
        fw_size="$(stat -c%s "$fw" 2>/dev/null || echo "?")"
        echo "  ${fw_name} (${fw_size} bytes)"
      done || true
      echo ""
      echo "Total firmware files: $(find "${OUT}/target/lib/firmware" -type f 2>/dev/null | wc -l)"
    else
      echo "(no firmware directory found)"
    fi

    echo ""
    echo "=== Kernel Modules (in target) ==="
    if [[ -d "${OUT}/target/lib/modules" ]]; then
      local mod_dir
      mod_dir="$(ls -d "${OUT}"/target/lib/modules/* 2>/dev/null | head -n 1 || true)"
      if [[ -d "$mod_dir" ]]; then
        echo "Kernel version: $(basename "$mod_dir")"
        echo ""
        echo "WiFi/Wireless modules:"
        find "$mod_dir" -name "*.ko" 2>/dev/null | { grep -iE 'wifi|wlan|80211|wireless|cfg80211|mac80211|rtl|rtw|ath|brcm|mt7' || true; } | head -20 || echo "  (none)"
        echo ""
        echo "Bluetooth modules:"
        find "$mod_dir" -name "*.ko" 2>/dev/null | { grep -iE 'bluetooth|bt|hci' || true; } | head -10 || echo "  (none)"
        echo ""
        echo "Total modules: $(find "$mod_dir" -name "*.ko" 2>/dev/null | wc -l)"
      fi
    else
      echo "(no modules directory found)"
    fi

  } > "$hw_summary"

  echo "Hardware config summary created: $hw_summary"

  # Also copy to target for runtime inspection

  # -------------------------------------------------------------------------
  # 5) Git repository pinning (all source trees)
  # -------------------------------------------------------------------------
  echo "[5/8] Pinning Git repositories..."

  # git refuses to read a repository owned by another uid ("detected dubious
  # ownership", safe.directory). The build container runs as root over a
  # builder-owned mount, so EVERY rev-parse below failed, get_git_info emitted
  # nothing, and the provenance record came out empty — reported only as a WARN.
  # `-c safe.directory=` and GIT_CONFIG_* are deliberately ignored for this
  # setting (otherwise the protection would be trivially bypassable), so a
  # global config entry is the only mechanism that works. Verified in the
  # container: -c fails, env fails, global config succeeds.
  local _repo_root="${SCRIPT_DIR%/scripts}"
  for _sd in "$_repo_root" "$HAOS_DIR" "$BUILDROOT_DIR" "$BR2EXT_IHOST" "$BR2EXT_NETBIRD"; do
    [[ -n "$_sd" ]] && git config --global --add safe.directory "$_sd" 2>/dev/null || true
  done

  # Helper to get git info as JSON. Returns non-zero and says so when it cannot
  # read the repo — the old version returned success while emitting nothing,
  # which is how the separator ended up without an entry beside it.
  get_git_info() {
    local repo_path="$1"
    local repo_name="$2"
    local commit branch remote_url dirty

    if ! git -C "$repo_path" rev-parse --git-dir &>/dev/null; then
      echo "WARN: ${repo_name} (${repo_path}) is not a readable git repository — provenance for it will be MISSING" >&2
      return 1
    fi
    commit="$(git -C "$repo_path" rev-parse HEAD 2>/dev/null || echo "unknown")"
    branch="$(git -C "$repo_path" rev-parse --abbrev-ref HEAD 2>/dev/null || echo "unknown")"
    remote_url="$(git -C "$repo_path" remote get-url origin 2>/dev/null || echo "unknown")"
    dirty="$(git -C "$repo_path" status --porcelain 2>/dev/null | wc -l)"
    cat <<GITEOF
    "${repo_name}": {
      "path": "${repo_path}",
      "commit": "${commit}",
      "branch": "${branch}",
      "remote": "${remote_url}",
      "dirty_files": ${dirty}
    }
GITEOF
  }

  # Emit the separator only once an entry actually exists. The old code decided
  # the comma from "the directory is present" and then called a helper that
  # could produce nothing, which is what made the JSON invalid.
  GA_PINS_ENTRIES=""
  add_repo_pin() {
    local _j
    _j="$(get_git_info "$1" "$2")" || return 0
    [[ -n "$_j" ]] || return 0
    if [[ -z "$GA_PINS_ENTRIES" ]]; then
      GA_PINS_ENTRIES="$_j"
    else
      GA_PINS_ENTRIES="${GA_PINS_ENTRIES},
${_j}"
    fi
  }

  # Collect git info for all relevant repos
  {
    echo "{"
    echo '  "generated": "'$(date '+%Y-%m-%dT%H:%M:%S')'",'
    echo '  "build_id": "'${GA_BUILD_TIMESTAMP}'",'
    echo '  "repositories": {'

    [[ -d "$_repo_root" ]]     && add_repo_pin "$_repo_root"     "ha-operating-system"
    [[ -d "$HAOS_DIR" ]]       && add_repo_pin "$HAOS_DIR"       "haos"
    [[ -d "$BUILDROOT_DIR" ]]  && add_repo_pin "$BUILDROOT_DIR"  "buildroot"
    [[ -d "$BR2EXT_IHOST" ]]   && add_repo_pin "$BR2EXT_IHOST"   "$(basename "$BR2EXT_IHOST")"
    [[ -d "$BR2EXT_NETBIRD" ]] && add_repo_pin "$BR2EXT_NETBIRD" "buildroot-external"

    printf '%s\n' "$GA_PINS_ENTRIES"

    echo "  },"

    # -------------------------------------------------------------------------
    # 5) Tarball/download hashes from Buildroot
    # -------------------------------------------------------------------------
    echo "[6/8] Collecting package download hashes..." >&2

    echo '  "packages": ['

    # Buildroot keeps .hash files next to each package RECIPE
    # (package/<name>/<name>.hash), NOT in the download directory. The previous
    # version searched $(BUILDROOT_DIR)/dl and $(OUT)/dl for "*.hash" — measured
    # 2026-07-30: zero matches in either, and zero in the real BR2_DL_DIR
    # (/cache/dl) too, which holds 528 downloaded files and no .hash at all.
    # So this list has always been emitted empty. It was not a wrong path; the
    # premise about where hashes live was wrong.
    #
    # This reports its own COVERAGE rather than silently emitting []. A
    # provenance list that cannot say how much of the build it covers is not
    # evidence — same lesson as the CVE scan that reported 0/208 packages and
    # was accepted as a clean result.
    local pkg_first=true
    local _matched=0 _unmatched=0
    while read -r bdir; do
      [[ -n "$bdir" ]] || continue
      local _full _name _hash=""
      _full="$(basename "$bdir")"
      # Strip trailing version-looking segments ("gcc-final-13.4.0" -> "gcc-final")
      _name="$_full"
      while [[ "$_name" == *-* && "${_name##*-}" =~ ^[0-9] ]]; do _name="${_name%-*}"; done
      for _cand in "${BUILDROOT_DIR}/package/${_name}/${_name}.hash" \
                   "${BUILDROOT_DIR}/package/${_name#host-}/${_name#host-}.hash" \
                   "${HAOS_EXT}/package/${_name}/${_name}.hash" \
                   "${BR2EXT_IHOST}/package/${_name}/${_name}.hash" \
                   "${BR2EXT_NETBIRD}/package/${_name}/${_name}.hash"; do
        [[ -f "$_cand" ]] && { _hash="$_cand"; break; }
      done

      if [[ -n "$_hash" ]]; then
        _matched=$((_matched+1))
        while IFS= read -r line; do
          [[ "$line" =~ ^# ]] && continue
          [[ -z "$line" ]] && continue
          local algo hash filename
          read -r algo hash filename <<< "$line"
          [[ -z "$hash" ]] && continue
          [[ "$pkg_first" == "true" ]] || echo ","
          pkg_first=false
          cat <<PKGEOF
    {
      "package": "${_name}",
      "build_dir": "${_full}",
      "filename": "${filename}",
      "algorithm": "${algo}",
      "hash": "${hash}"
    }
PKGEOF
        done < "$_hash"
      else
        _unmatched=$((_unmatched+1))
      fi
    done < <(find "${OUT}/build" -maxdepth 1 -mindepth 1 -type d 2>/dev/null | sort) || true
    echo "Package hash coverage: ${_matched} matched, ${_unmatched} without a declared .hash (git-sourced packages have none by design)" >&2

    # Also capture any packages built from git (check stamps)
    if [[ -d "${OUT}/build" ]]; then
      for stamp in "${OUT}"/build/*/.stamp_downloaded; do
        [[ -f "$stamp" ]] || continue
        local pkg_dir
        pkg_dir="$(dirname "$stamp")"
        local pkg_name
        pkg_name="$(basename "$pkg_dir")"

        # Check if it's a git checkout
        if [[ -d "${pkg_dir}/.git" ]]; then
          local pkg_commit
          pkg_commit="$(git -C "$pkg_dir" rev-parse HEAD 2>/dev/null || echo "unknown")"

          [[ "$pkg_first" == "true" ]] || echo ","
          pkg_first=false

          cat <<PKGEOF
    {
      "package": "${pkg_name}",
      "type": "git",
      "commit": "${pkg_commit}"
    }
PKGEOF
        fi
      done
    fi

    echo "  ],"

    # -------------------------------------------------------------------------
    # 6) NetBird version (built via Buildroot)
    # -------------------------------------------------------------------------
    echo "[7/8] Recording NetBird version..." >&2

    echo '  "standalone_tools": {'
    echo '    "netbird": {'
    echo '      "version": "'${NETBIRD_TAG}'",'
    echo '      "source": "https://github.com/netbirdio/netbird",'
    echo '      "build": "buildroot golang-package"'
    echo '    }'
    echo '  },'

    # HA Core frontend version (resolved from core Docker image labels after build)
    echo '  "ha_core_frontend": {'
    echo '    "pyversion": "'${GA_FRONTEND_PYVERSION:-unknown}'",'
    echo '    "sha": "'${GA_FRONTEND_SHA:-unknown}'",'
    echo '    "branch_at_sha": "'${GA_FRONTEND_VERSION:-unknown}'"'
    echo '  },'

    # -------------------------------------------------------------------------
    # Host tool versions
    # -------------------------------------------------------------------------
    echo '  "host_environment": {'
    echo '    "gcc": "'$(gcc --version 2>/dev/null | head -n1 || echo "unknown")'",'
    echo '    "make": "'$(make --version 2>/dev/null | head -n1 || echo "unknown")'",'
    echo '    "bash": "'${BASH_VERSION:-unknown}'",'
    echo '    "kernel": "'$(uname -r)'",'
    echo '    "hostname": "'$(hostname)'"'
    echo '  }'

    echo "}"
  } > "$pins_file"

  # Validate the provenance record — FAIL CLOSED.
  #
  # This used to print "WARN: JSON validation failed" and carry on, so an
  # unparseable provenance record shipped as release evidence. It did: the
  # 2026-07-30 build emitted `"repositories": {\n,\n,\n}` — bare commas, no
  # entries — and the build reported success. A record nobody can parse proves
  # nothing about what went into the image, and the point of the file is to be
  # the answer to "what was this built from".
  #
  # jq missing is also a failure, not a pass: it means the check did not run,
  # and "did not run" must never read like "passed".
  if ! command -v jq &>/dev/null; then
    echo "ERROR: jq not available — the provenance record CANNOT BE VERIFIED." >&2
    echo "       A build whose source-pins.json was never validated is not release evidence." >&2
    return 1
  fi
  if ! jq . "$pins_file" > "${pins_file}.tmp" 2>/dev/null; then
    echo "ERROR: source-pins.json is not valid JSON — the provenance record is unusable." >&2
    echo "       First 20 lines:" >&2
    head -20 "$pins_file" | sed 's/^/         /' >&2
    rm -f "${pins_file}.tmp"
    return 1
  fi
  mv "${pins_file}.tmp" "$pins_file"

  # Valid JSON is not the same as populated JSON. An empty repositories object
  # parses fine and still records nothing.
  local _nrepos
  _nrepos="$(jq -r '.repositories | length' "$pins_file" 2>/dev/null || echo 0)"
  if [[ "${_nrepos:-0}" -lt 1 ]]; then
    echo "ERROR: source-pins.json records ZERO source repositories." >&2
    echo "       Valid JSON, no content — this is the failure mode that hid for months." >&2
    echo "       Most likely cause: git cannot read the trees (safe.directory)." >&2
    return 1
  fi
  echo "Source pins validated: $pins_file (${_nrepos} repositories)"


  # -------------------------------------------------------------------------
  # Create reproducibility manifest
  # -------------------------------------------------------------------------
  echo "Creating reproducibility manifest..."

  local manifest="${cfg_dir}/MANIFEST.txt"
  {
    echo "=========================================="
    echo "GA Build Configuration Archive"
    echo "=========================================="
    echo "Build ID:        ${GA_BUILD_TIMESTAMP}"
    echo "Build Date:      $(date '+%Y-%m-%d %H:%M:%S')"
    echo "Defconfig:       ${DEFCONFIG}"
    echo ""
    echo "Contents:"
    echo "  buildroot.config     - Final Buildroot .config"
    echo "  kernel.config        - Final Linux kernel .config"
    echo "  ${DEFCONFIG}         - Original defconfig"
    echo "  kernel-fragments/    - Kernel config fragments"
    echo "  device-tree/         - DTB files and DTS sources"
    echo "  source-pins.json     - Git SHAs and tarball hashes"
    echo ""
    echo "File checksums:"
    find "$cfg_dir" -type f ! -name "MANIFEST.txt" -exec sha256sum {} \;
  } > "$manifest"

  # Also copy configs into target rootfs for runtime inspection

  # -------------------------------------------------------------------------
  # 7) Container image digest lockfile (pin by SHA256, not just tag)
  # -------------------------------------------------------------------------
  echo "[8/8] Creating container image digest lockfile..."

  local container_lock="${cfg_dir}/container-images.lock"
  local images_dir
  images_dir="$(ls -d ${OUT}/build/hassio-*/images 2>/dev/null | head -n 1 || true)"

  {
    echo "# Container Image Lockfile"
    echo "# Generated: $(date '+%Y-%m-%dT%H:%M:%S')"
    echo "# Build ID: ${GA_BUILD_TIMESTAMP}"
    echo "#"
    echo "# Format: <full-image-reference>  <sha256-digest>  <tar-file-sha256>"
    echo "# Use these digests to pull exact same images for reproducible builds"
    echo "#"

    if [[ -d "$images_dir" ]]; then
      for tarfile in "$images_dir"/*.tar; do
        [[ -f "$tarfile" ]] || continue

        local basename
        basename="$(basename "$tarfile" .tar)"

        # Parse: ghcr.io_home-assistant_armv7-hassio-audio_2025.08.0@sha256_425378ab...
        if [[ "$basename" =~ ^([^_]+)_(.+)_([^_]+)@sha256_([a-f0-9]+)$ ]]; then
          local registry="${BASH_REMATCH[1]}"
          local middle="${BASH_REMATCH[2]}"
          local tag="${BASH_REMATCH[3]}"
          local digest="${BASH_REMATCH[4]}"

          # Reconstruct image reference
          local image_ref="${registry}/${middle//_//}:${tag}"
          local tar_sha256
          tar_sha256="$(sha256sum "$tarfile" | cut -d' ' -f1)"

          echo "${image_ref}  sha256:${digest}  tar:${tar_sha256}"
        fi
      done
    else
      echo "# WARNING: No container images directory found"
    fi
  } > "$container_lock"

  echo "Container lockfile created: $container_lock"

  # Also create a JSON version for programmatic access
  local container_lock_json="${cfg_dir}/container-images.lock.json"
  {
    echo "{"
    echo '  "generated": "'$(date '+%Y-%m-%dT%H:%M:%S')'",'
    echo '  "build_id": "'${GA_BUILD_TIMESTAMP}'",'
    echo '  "images": ['

    local first=true
    if [[ -d "$images_dir" ]]; then
      for tarfile in "$images_dir"/*.tar; do
        [[ -f "$tarfile" ]] || continue

        local basename
        basename="$(basename "$tarfile" .tar)"

        if [[ "$basename" =~ ^([^_]+)_(.+)_([^_]+)@sha256_([a-f0-9]+)$ ]]; then
          local registry="${BASH_REMATCH[1]}"
          local middle="${BASH_REMATCH[2]}"
          local tag="${BASH_REMATCH[3]}"
          local digest="${BASH_REMATCH[4]}"

          local image_ref="${registry}/${middle//_//}:${tag}"
          local tar_sha256
          tar_sha256="$(sha256sum "$tarfile" | cut -d' ' -f1)"

          [[ "$first" == "true" ]] || echo ","
          first=false

          cat <<CONTAINEREOF
    {
      "image": "${image_ref}",
      "digest": "sha256:${digest}",
      "tar_sha256": "${tar_sha256}",
      "tar_file": "$(basename "$tarfile")"
    }
CONTAINEREOF
        fi
      done
    fi

    echo "  ]"
    echo "}"
  } > "$container_lock_json"

  # Validate JSON
  if command -v jq &>/dev/null; then
    if jq . "$container_lock_json" > "${container_lock_json}.tmp" 2>/dev/null; then
      mv "${container_lock_json}.tmp" "$container_lock_json"
    else
      rm -f "${container_lock_json}.tmp"
    fi
  fi

  echo "=== Build configuration archive complete: ${cfg_dir} ==="
  ls -la "$cfg_dir"
}

# collect_build_evidence — file this build's release evidence.
#
# ORDER (Odoo #1946): this is invoked from the main flow AFTER archive_build_configs
# (MANIFEST.txt, source-pins.json, container lockfile), archive_legal_info
# (LICENSE-SUMMARY.txt), generate_sbom + assert_prod_sbom (sbom-cyclonedx.json,
# sbom-containers.json). It used to run INSIDE archive_build_configs, before
# generate_sbom, so every bake logged "required evidence missing or empty" and was
# marked "cannot be promoted" (BOSv1.6.0-rc4, BOSv1.6.0-rc12, BOSv1.5.4-rc1). On an
# incremental tree it could instead file the PREVIOUS build's files as this build's
# evidence. tests/gates/evidence_order/selftest.sh judges the live call order.
#
collect_build_evidence() {
  # Capture the evidence NOW, not at promotion time.
  #
  # images/configs/ is a FIXED path — cfg_dir="${OUT}/images/configs" — so every
  # build overwrites it. The previous build's provenance is gone the moment the
  # next build starts, which is sooner than any retention policy. Collecting at
  # promotion time would therefore collect whatever happened to be built last,
  # not what is being promoted.
  #
  # So every build files its own evidence under a version+build-id directory that
  # nothing overwrites and ota-cleanup.sh never touches. Promotion then only has
  # to publish the one directory matching the artefact it is promoting.
  #
  # Failure here does NOT fail the build: the image is already built and valid,
  # and refusing it over a bookkeeping step would be the wrong trade. It is loud
  # instead, and the promotion step is where absence becomes fatal.
  local _ev_script="${SCRIPT_DIR}/ops/collect-release-evidence.sh"
  local _ev_root="${GA_EVIDENCE_ROOT:-/build/release-evidence}"
  local _ev_ver
  _ev_ver="$(sed -n "s/^${GA_RELEASE_KEY}:[[:space:]]*\([^[:space:]#]*\).*/\1/p" "${SCRIPT_DIR}/../version.yaml" 2>/dev/null | head -1)"
  if [[ -x "$_ev_script" && -n "$_ev_ver" ]]; then
    # Fail closed AT THE POINT OF USE: the collector requires these. If one is absent
    # now it is a real defect (not ordering) — name it before the collector does.
    local _ev_f _ev_missing=""
    for _ev_f in "${OUT}/images/configs/MANIFEST.txt" "${OUT}/images/configs/source-pins.json" "${OUT}/images/sbom-containers.json"; do
      [[ -s "$_ev_f" ]] || _ev_missing+="${_ev_f} "
    done
    # Stale guard: the files must belong to THIS build. generate_sbom can `return` early
    # and leave an earlier build's sbom-containers.json on an incremental tree.
    grep -qE "^Build ID:[[:space:]]+${GA_BUILD_TIMESTAMP}[[:space:]]*$" "${OUT}/images/configs/MANIFEST.txt" 2>/dev/null \
      || _ev_missing+="MANIFEST.txt(stale-build-id) "
    grep -q "\"build_id\": \"${GA_BUILD_TIMESTAMP}\"" "${OUT}/images/sbom-containers.json" 2>/dev/null \
      || _ev_missing+="sbom-containers.json(stale-build-id) "
    if [[ -n "$_ev_missing" ]]; then
      echo "ERROR: release evidence inputs missing, empty or from another build (want build ${GA_BUILD_TIMESTAMP}): ${_ev_missing}" >&2
      echo "WARNING: release-evidence collection FAILED — this build cannot be promoted until it is re-run" >&2
      return 0
    fi
    mkdir -p "${_ev_root}"
    if "$_ev_script" "$OUT" "$_ev_ver" "${_ev_root}/${GA_BUILD_TIMESTAMP}"; then
      echo "Release evidence filed: ${_ev_root}/${GA_BUILD_TIMESTAMP}/${_ev_ver}"
    else
      echo "WARNING: release-evidence collection FAILED — this build cannot be promoted until it is re-run" >&2
    fi
  else
    echo "WARNING: release-evidence collector or gaos_release missing — nothing filed for this build" >&2
  fi
}

# -----------------------------------------------------------------------------
# Software Bill of Materials (SBOM) generation
# -----------------------------------------------------------------------------

# Generate SBOMs:
#   1) CycloneDX SBOM for Buildroot packages (standards-compliant, fast)
#   2) Container image inventory (not covered by Buildroot's tooling)
# Enrich a CycloneDX SBOM in place with NVD vulnerability analysis.
#
# Uses Buildroot's own `support/scripts/cve-check`, which is the tool built for
# exactly this input: it matches on the `cpe` our SBOM carries (trivy keys on
# `purl`, which Buildroot does not emit — that is why the old trivy step scanned
# 0 of 208 packages), writes CycloneDX `analysis.state` (= VEX, natively), and
# preserves the per-package `<PKG>_IGNORE_CVES` entries Buildroot pre-seeds.
#
# On success a `ga:cve-check` marker is written into metadata.properties so
# downstream consumers can tell an ENRICHED SBOM from a bare one. Without that
# marker scan-cves.sh treats the OS scan as having no coverage and fails closed.
enrich_sbom_with_cves() {
  local sbom="$1"
  local cve_check="${BUILDROOT_DIR}/support/scripts/cve-check"
  local nvd_path="${GA_NVD_PATH:-${BUILDROOT_DIR}/dl/buildroot-nvd}"

  [[ -f "$sbom" ]] || return 0
  if [[ ! -f "$cve_check" ]]; then
    echo "WARN: cve-check not found at ${cve_check} — SBOM stays un-enriched"
    return 0
  fi

  echo "Enriching SBOM with NVD vulnerability analysis (cve-check)..."
  local nvd_args=(--nvd-path "$nvd_path")
  # The NVD mirror is a git clone; skip the refresh when explicitly asked
  # (offline builds) or when the mirror is already present and GA_NVD_OFFLINE=1.
  [[ "${GA_NVD_OFFLINE:-0}" == "1" ]] && nvd_args+=(--no-nvd-update)

  # Debian 11 build container ships Python 3.9, which cannot even import
  # cve-check (it annotates a return as `str | None`, evaluated eagerly before
  # 3.10). Route through the shim on old interpreters; call directly on new
  # ones so the stopgap disappears by itself once the image is upgraded.
  local runner=(python3 "$cve_check")
  if ! python3 -c 'import sys; sys.exit(0 if sys.version_info >= (3,10) else 1)' 2>/dev/null; then
    local shim="${SCRIPT_DIR:-/build/scripts}/run-cve-check.py"
    if [[ -f "$shim" ]]; then
      echo "  python3 $(python3 -c 'import sys;print("%d.%d"%sys.version_info[:2])') < 3.10 — using run-cve-check.py shim"
      runner=(python3 "$shim" "$cve_check")
    else
      echo "WARN: python3 < 3.10 and no shim at ${shim} — cve-check cannot run"
      return 0
    fi
  fi

  # --include-resolved: cve-check also records every NVD entry that matched a
  # component's CPE but does not affect its version. sbom-cve-annotate.py turns
  # those into a per-component match count (ga:nvd-matches — the per-package
  # coverage measure scan-cves.sh --package-coverage asserts), adds the fixed
  # upstream version to every exploitable finding (ga:fixed-in — what policy D1
  # keys on), and drops the `resolved` entries again so the SBOM keeps its size.
  # If the annotation fails, the SBOM stays un-annotated and the gate reports
  # that as broken coverage — it is never read as clean.
  nvd_args+=(--include-resolved)
  local annotate="${SCRIPT_DIR:-/build/scripts}/sbom-cve-annotate.py"

  local enriched="${sbom}.enriched"
  if "${runner[@]}" -i "$sbom" "${nvd_args[@]}" -o "$enriched" 2>&1 | tail -20; then
    if [[ -s "$enriched" ]] && jq -e '.components' "$enriched" >/dev/null 2>&1; then
      if [[ -f "$annotate" ]]; then
        python3 "$annotate" "$enriched" "$nvd_path" \
          || echo "WARN: sbom-cve-annotate.py failed — per-package coverage and D1 fix data are missing; the CVE gate will report the coverage as broken"
      else
        echo "WARN: ${annotate} not found — per-package coverage and D1 fix data are missing"
      fi
      # Stamp the marker so a bare SBOM can never be mistaken for a scanned one.
      jq --arg ts "$(date -Iseconds)" \
         '.metadata.properties = ((.metadata.properties // [])
            + [{name:"ga:cve-check", value:$ts}])' \
         "$enriched" > "${enriched}.stamped" 2>/dev/null \
        && mv "${enriched}.stamped" "$sbom" \
        && rm -f "$enriched" \
        && echo "  SBOM enriched: $(jq '[.vulnerabilities // [] | .[] | select(.analysis.state == "exploitable")] | length' "$sbom" 2>/dev/null) exploitable, $(jq '[.vulnerabilities // []] | flatten | length' "$sbom" 2>/dev/null) total entries" \
        && return 0
    fi
    echo "WARN: cve-check produced no usable output — SBOM stays un-enriched"
  else
    echo "WARN: cve-check failed — SBOM stays un-enriched"
  fi
  rm -f "$enriched" "${enriched}.stamped"
  return 0
}

generate_sbom() {
  echo "=== Generating Software Bill of Materials ==="

  # --- 1) CycloneDX SBOM from Buildroot (packages only) ---
  local cyclonedx="${OUT}/images/sbom-cyclonedx.json"
  local generate_tool="${BUILDROOT_DIR}/utils/generate-cyclonedx"

  if [[ -x "$generate_tool" ]] || [[ -f "$generate_tool" ]]; then
    echo "Generating CycloneDX SBOM via Buildroot show-info..."
    local sbom_err="${OUT}/images/.sbom-err.log"
    local show_info_json="${OUT}/images/.show-info.json"

    # Diagnostic: verify .config exists (required for show-info to list packages)
    if [[ ! -f "${OUT}/.config" ]]; then
      echo "WARN: ${OUT}/.config not found, show-info will produce empty output"
    fi

    # Clear MAKEFLAGS to prevent stale jobserver file descriptors from the
    # previous parallel build from interfering with this standalone make call.
    # GNU Make inherits MAKEFLAGS (including --jobserver-auth=R,W) via the
    # environment; when the parent make has exited, those FDs are closed and
    # the child make can fail silently on Make 4.3 (Debian Bullseye).
    local saved_makeflags="${MAKEFLAGS:-}"
    unset MAKEFLAGS

    # Step 1: collect show-info JSON (separate from pipe so errors are visible)
    if make --no-print-directory -C "$BUILDROOT_DIR" O="$OUT" BR2_EXTERNAL="$BR2_EXTERNAL_PATH" \
        show-info > "$show_info_json" 2>"$sbom_err"; then
      # Verify JSON is non-empty before feeding to generator
      if [[ ! -s "$show_info_json" ]]; then
        echo "WARN: make show-info exited 0 but produced empty output"
        echo "  .config exists: $(test -f "${OUT}/.config" && echo yes || echo NO)"
        echo "  BR2_HAVE_DOT_CONFIG: $(grep -c 'BR2_HAVE_DOT_CONFIG=y' "${OUT}/.config" 2>/dev/null || echo 'missing')"
        echo "  make version: $(make --version 2>/dev/null | head -1)"
        # Diagnostic: try show-targets (simpler, same PACKAGES variable)
        local target_count
        target_count="$(make --no-print-directory -C "$BUILDROOT_DIR" O="$OUT" \
            BR2_EXTERNAL="$BR2_EXTERNAL_PATH" show-targets 2>/dev/null | wc -w)"
        echo "  show-targets package count: ${target_count:-0}"
        cat "$sbom_err" 2>/dev/null | head -10
        rm -f "$show_info_json" "$sbom_err"
        export MAKEFLAGS="$saved_makeflags"
        return
      fi
      echo "  show-info JSON size: $(wc -c < "$show_info_json") bytes"
      # Step 2: feed JSON into the CycloneDX generator
      if python3 "$generate_tool" -i "$show_info_json" > "$cyclonedx" 2>>"$sbom_err"; then
        echo "CycloneDX SBOM generated: $cyclonedx"
        if command -v jq &>/dev/null; then
          jq . "$cyclonedx" > "${cyclonedx}.tmp" 2>/dev/null && mv "${cyclonedx}.tmp" "$cyclonedx"
        fi
        # Go modules: buildroot lists the Go packages, not the ~100s of modules
        # compiled into their binaries (Odoo #1272). Read them from the binaries
        # (build info, same reader as GOTC-05). Fails the build, loudly, when Go
        # binaries exist and zero modules come out - no silent fall-back to a
        # package-only SBOM. Runs BEFORE cve-check so the components exist when
        # the SBOM is enriched.
        if ! ga_go_sbom_augment "$cyclonedx" "${OUT}/target" "${OUT}/host/bin/go" \
              "${OUT}/build/packages-file-list.txt" "${SCRIPT_DIR:-/build/scripts}/go-sbom-merge.py"; then
          echo "ERROR: Go module extraction for the SBOM failed (see GO-SBOM ERROR above) - Odoo #1272"
          export MAKEFLAGS="$saved_makeflags"
          rm -f "$show_info_json" "$sbom_err"
          return 1
        fi
        enrich_sbom_with_cves "$cyclonedx"
      else
        echo "WARN: CycloneDX generator failed (see ${sbom_err}):"
        cat "$sbom_err" 2>/dev/null | head -20
        rm -f "$cyclonedx"
      fi
    else
      echo "WARN: make show-info failed (exit $?) (see ${sbom_err}):"
      cat "$sbom_err" 2>/dev/null | head -20
    fi
    rm -f "$show_info_json" "$sbom_err"
    export MAKEFLAGS="$saved_makeflags"
  else
    echo "WARN: generate-cyclonedx not found at $generate_tool, skipping CycloneDX SBOM"
  fi

  # --- 2) Container image inventory ---
  local containers_file="${OUT}/images/sbom-containers.json"
  local version_json
  version_json="$(ls ${OUT}/build/hassio-*/version.json 2>/dev/null | head -n 1 || true)"
  local images_dir
  images_dir="$(ls -d ${OUT}/build/hassio-*/images 2>/dev/null | head -n 1 || true)"

  echo "Generating container image inventory..."
  {
    echo "{"
    echo '  "generated": "'$(date '+%Y-%m-%dT%H:%M:%S')'",'
    echo '  "build_id": "'${GA_BUILD_TIMESTAMP}'",'
    echo '  "standalone": {'
    echo '    "netbird": { "version": "'${NETBIRD_TAG}'" }'
    echo '  },'
    echo '  "containers": ['

    local first=true

    if [[ -f "$version_json" ]] && command -v jq &>/dev/null; then
      # Parse from version.json (preferred — has all metadata)
      # Arch and machine are the board's (iHost: armv7 / tinker); components the
      # board declares it does not bake are not listed as baked.
      local inv_arch inv_machine
      inv_arch="$(sed -n 's/^BR2_PACKAGE_HASSIO_ARCH="\(.*\)"$/\1/p' "${OUT}/.config" 2>/dev/null | head -n 1)"
      inv_machine="$(sed -n 's/^BR2_PACKAGE_HASSIO_MACHINE="\(.*\)"$/\1/p' "${OUT}/.config" 2>/dev/null | head -n 1)"
      inv_arch="${inv_arch:-armv7}"; inv_machine="${inv_machine:-tinker}"
      for comp in supervisor dns audio cli multicast observer; do
        local ver img
        if board_skips "$comp"; then continue; fi
        ver="$(jq -r ".${comp} // \"unknown\"" "$version_json")"
        img="$(jq -r ".images.${comp} // \"unknown\"" "$version_json" | sed "s/{arch}/${inv_arch}/g")"
        [[ "$first" == "true" ]] || echo ","
        first=false
        echo "    { \"name\": \"${comp}\", \"image\": \"${img}\", \"version\": \"${ver}\" }"
      done
      # core uses {machine} not {arch}
      if ! board_skips core; then
        local core_ver core_img
        core_ver="$(jq -r '.core // "unknown"' "$version_json")"
        core_img="$(jq -r '.images.core // "unknown"' "$version_json" | sed "s/{machine}/${inv_machine}/g")"
        [[ "$first" == "true" ]] || echo ","
        first=false
        echo "    { \"name\": \"core\", \"image\": \"${core_img}\", \"version\": \"${core_ver}\" }"
      fi

    elif [[ -d "$images_dir" ]]; then
      # Fallback: parse from tar filenames
      for tarfile in "$images_dir"/*.tar; do
        [[ -f "$tarfile" ]] || continue
        local bn
        bn="$(basename "$tarfile" .tar)"
        if [[ "$bn" =~ ^([^_]+)_(.+)_([^_]+)@sha256_([a-f0-9]+)$ ]]; then
          [[ "$first" == "true" ]] || echo ","
          first=false
          local img="${BASH_REMATCH[1]}/${BASH_REMATCH[2]//_//}:${BASH_REMATCH[3]}"
          echo "    { \"image\": \"${img}\", \"digest\": \"sha256:${BASH_REMATCH[4]}\" }"
        fi
      done
    fi

    echo "  ]"
    echo "}"
  } > "$containers_file"

  # Validate
  if command -v jq &>/dev/null; then
    jq . "$containers_file" > "${containers_file}.tmp" 2>/dev/null && \
      mv "${containers_file}.tmp" "$containers_file"
  fi
  echo "Container inventory generated: $containers_file"

  # NOT installed into the target rootfs, on purpose.
  #
  # These used to be copied to /etc/ga-sbom-*.json. They never arrived: the copy
  # runs ~2 minutes AFTER rootfs.erofs is sealed (measured 2026-07-30, confirmed
  # absent on K31 after a fresh flash), so the code looked like it shipped an SBOM
  # and did not.
  #
  # Fixing the ordering was the obvious move and it is the wrong one. The SBOM's
  # home is $(OUT)/images — the artifact directory, next to configs/, legal-info/
  # and reports/ — and that copy was always intact. Shipping a second copy on the
  # device would add a component-and-version inventory to a read-only 300 MB
  # system partition, readable by anyone with filesystem access to a unit sitting
  # in a customer's home, to answer a question /etc/ga-build-id and GA_RELEASE
  # already answer precisely.
  #
  # So the dead copy is deleted rather than repaired. Operator decision 2026-07-30.

  echo "=== SBOM generation complete ==="
}

# assert_prod_sbom — fail-closed gate for the CycloneDX SBOM, mirroring the CVE
# scan gate (generation lives in generate_sbom; the fail-closed decision lives
# here, at the call site). A prod release must carry an SBOM with real coverage;
# an SBOM that is absent, empty, or has zero components is a failure. Asserted on
# the ARTIFACT (and its component count) rather than a return code, so the
# `generate_sbom 2>&1 | tee` pipeline at the call site cannot hide it — a bare
# `return 1` there reports tee's status, not the SBOM's (#772). Every build is a
# release build since ADR-0027 D9, so there is no warn-only branch any more; the
# name is kept because SBOM-03 extracts and drives this function by name.
assert_prod_sbom() {
  local gen_rc="${1:-0}"
  local sbom="${OUT}/images/sbom-cyclonedx.json"
  local components=0
  if [[ -s "$sbom" ]] && command -v jq &>/dev/null; then
    components="$(jq '(.components // []) | length' "$sbom" 2>/dev/null || echo 0)"
  fi
  if [[ ! -s "$sbom" ]]; then
    echo "ERROR: the build produced no CycloneDX SBOM (${sbom} absent or empty)"
    echo "       An image must not ship without an SBOM. See Odoo #772."
    exit 1
  fi
  if [[ "${components:-0}" -eq 0 ]]; then
    echo "ERROR: CycloneDX SBOM has ZERO components (${sbom})"
    echo "       Coverage, not exit code: a generator that ran over zero packages"
    echo "       is a failure. See Odoo #772."
    exit 1
  fi
  if [[ "${gen_rc}" -ne 0 ]]; then
    echo "ERROR: SBOM generation returned ${gen_rc} — refusing to continue (#772)"
    exit 1
  fi
  echo "SBOM OK: ${components} components (fail-closed)"
}

# -----------------------------------------------------------------------------
# Image renaming and provisioning image creation
# -----------------------------------------------------------------------------

# Discover the original image basename produced by buildroot (e.g., haos_ihost-16.3)
# Returns the path without extension.
get_original_image_basename() {
  local img meta maj min suf ver stale
  # The image THIS build produced is named after the OS version in meta
  # (name.sh: <id>_<board>-<MAJOR>.<MINOR>[.<SUFFIX>]). Select it by that exact
  # version. "The first haos_* that find returns" picked in directory order, and
  # a haos_* left by an earlier build that died before this rename (another
  # version — e.g. 16.3.1.9 next to 16.3.1.10) could be renamed and shipped
  # under this build's timestamp.
  meta="${HAOS_EXT}/meta"
  maj="$(sed -n 's/^VERSION_MAJOR="\(.*\)"$/\1/p' "$meta" 2>/dev/null)"
  min="$(sed -n 's/^VERSION_MINOR="\(.*\)"$/\1/p' "$meta" 2>/dev/null)"
  suf="$(sed -n 's/^VERSION_SUFFIX="\(.*\)"$/\1/p' "$meta" 2>/dev/null)"
  if [[ -z "$maj" || -z "$min" ]]; then
    echo "ERROR: cannot read VERSION_MAJOR/VERSION_MINOR from ${meta}" >&2
    return 1
  fi
  ver="${maj}.${min}${suf:+.${suf}}"
  img="$(find "${OUT}/images" -maxdepth 1 \( -name "haos_*-${ver}.img.xz" -o -name "haos_*-${ver}.img" \) 2>/dev/null | head -n 1 || true)"
  stale="$(find "${OUT}/images" -maxdepth 1 \( -name 'haos_*.img.xz' -o -name 'haos_*.img' \) \
             ! -name "haos_*-${ver}.img.xz" ! -name "haos_*-${ver}.img" -printf '%f ' 2>/dev/null || true)"
  if [[ -n "$stale" ]]; then
    echo "WARNING: ${OUT}/images holds haos_* images of another OS version (${stale% }) — ignored; this build is ${ver}" >&2
  fi
  if [[ -z "$img" ]]; then
    echo "ERROR: No haos_*-${ver}.img or .img.xz found in ${OUT}/images (meta says ${ver})" >&2
    return 1
  fi
  # Strip .img.xz or .img extension
  img="${img%.xz}"
  img="${img%.img}"
  echo "$img"
}

# Rename images with ga-build-id timestamp suffix and the `prod` tag
# haos_ihost-16.3.1.1.img.xz -> bos_ihost-16.3.1.1_prod_20260119123045.img.xz
# haos_ihost-16.3.1.1.raucb  -> bos_ihost-16.3.1.1_prod_20260119123045.raucb
#
# The tag is a constant since ADR-0027 D9 (one build). It stays in the name
# because consumers match on it: ga-ops release-train refuses to stage a bundle
# that is not `*_prod_*`, and release.sh / push-ota.sh examples use it.
rename_images_with_build_id() {
  local orig_base new_base
  orig_base="$(get_original_image_basename)" || return 1

  # Convert haos_ prefix to bos_ and append environment + timestamp
  local orig_name new_name
  local env_tag="prod"
  orig_name="$(basename "$orig_base")"
  new_name="${orig_name/haos_/bos_}_${env_tag}_${GA_BUILD_TIMESTAMP}"
  new_base="$(dirname "$orig_base")/${new_name}"

  echo "Renaming images: ${orig_name} -> ${new_name}"

  # Rename .img.xz (compressed disk image)
  if [[ -f "${orig_base}.img.xz" ]]; then
    mv -v "${orig_base}.img.xz" "${new_base}.img.xz"
  elif [[ -f "${orig_base}.img" ]]; then
    # If not compressed yet, rename the .img
    mv -v "${orig_base}.img" "${new_base}.img"
  fi

  # Rename .raucb (RAUC bundle)
  if [[ -f "${orig_base}.raucb" ]]; then
    mv -v "${orig_base}.raucb" "${new_base}.raucb"
  fi

  # Generate sha256 checksums for output images
  echo "Generating sha256 checksums..."
  for img in "${new_base}.img.xz" "${new_base}.img" "${new_base}.raucb"; do
    if [[ -f "$img" ]]; then
      ga_write_sha_sidecar "$img" || exit 1
      echo "  $(basename "${img}.sha256")"
    fi
  done

  # Export for use by provisioning image creation
  export GA_IMAGE_BASENAME="${new_base}"
  echo "GA_IMAGE_BASENAME=${GA_IMAGE_BASENAME}"
}

ensure_host_genimage() {
  if command -v genimage >/dev/null 2>&1; then
    echo "genimage found in PATH: $(command -v genimage)"
    return 0
  fi

  # If Buildroot already built it, just use it
  if [[ -x "${OUT}/host/bin/genimage" ]]; then
    export PATH="${OUT}/host/bin:${PATH}"
    echo "Using Buildroot host genimage: ${OUT}/host/bin/genimage"
    return 0
  fi

  echo "genimage not found; building Buildroot host-genimage..."
  make -C "$BUILDROOT_DIR" O="$OUT" BR2_EXTERNAL="$BR2_EXTERNAL_PATH" host-genimage
  export PATH="${OUT}/host/bin:${PATH}"

  command -v genimage >/dev/null 2>&1 || {
    echo "ERROR: host-genimage build succeeded but genimage still not in PATH" >&2
    exit 1
  }
}


# Create a provisioning (factory) image that embeds the .img.xz inside /mnt/data/images/
# This requires:
#  1) Creating a larger data partition that can hold the embedded image
#  2) Copying the .img.xz into the data partition filesystem
#  3) Regenerating the disk image with the larger data partition
create_provisioning_image() {
  local img_xz="${GA_IMAGE_BASENAME}.img.xz"

  if [[ ! -f "$img_xz" ]]; then
    echo "ERROR: Cannot create provisioning image - ${img_xz} not found" >&2
    return 1
  fi

  echo "=== Creating provisioning image ==="

  # Calculate required data partition size
  local img_size_bytes img_size_mb data_size_mb
  img_size_bytes="$(stat -c%s "$img_xz")"
  img_size_mb=$(( (img_size_bytes / 1024 / 1024) + 1 ))  # Round up to MB

  # Add margin: original DATA_SIZE (1280M default) + embedded image size + 128M buffer
  local orig_data_size_mb=1280
  data_size_mb=$(( orig_data_size_mb + img_size_mb + 128 ))

  echo "Embedded image size: ${img_size_mb}M"
  echo "Provisioning data partition size: ${data_size_mb}M"

  # Create a temporary directory for the provisioning data partition content
  local prov_data_dir="${OUT}/build/provisioning-data"
  rm -rf "$prov_data_dir"
  mkdir -p "${prov_data_dir}/images"

  # Copy the compressed image into the data partition content
  local embedded_name
  embedded_name="$(basename "$img_xz")"
  cp -v "$img_xz" "${prov_data_dir}/images/${embedded_name}"

  # Create the provisioning data.ext4 image
  local prov_data_img="${OUT}/images/data-provisioning.ext4"
  echo "Creating provisioning data partition: ${prov_data_img} (${data_size_mb}M)"

  # Create ext4 filesystem with the embedded image
  rm -f "$prov_data_img"
  truncate -s "${data_size_mb}M" "$prov_data_img"
  mkfs.ext4 -q -L hassos-data -d "$prov_data_dir" "$prov_data_img"

  # Now we need to create a new disk image using the provisioning data partition
  # We'll use genimage with a modified DATA_IMAGE path
  local prov_img="${GA_IMAGE_BASENAME}_provisioning.img"
  echo "Creating provisioning disk image: ${prov_img}"

  # Save original data image path and set provisioning one
  local orig_data_image="${OUT}/images/data.ext4"

  # Backup original data.ext4 and replace with provisioning version
  if [[ -f "$orig_data_image" ]]; then
    mv "$orig_data_image" "${orig_data_image}.orig"
  fi
  mv "$prov_data_img" "$orig_data_image"

  # Recalculate disk size for provisioning image
  # DISK_SIZE needs to accommodate the larger data partition
  local orig_disk_size="${DISK_SIZE:-3800M}"
  local disk_size_num="${orig_disk_size%M}"
  local extra_mb=$(( data_size_mb - orig_data_size_mb ))
  local prov_disk_size_mb=$(( disk_size_num + extra_mb ))

  echo "Provisioning disk size: ${prov_disk_size_mb}M (original: ${orig_disk_size})"

  # Run genimage to create the provisioning disk image
  local genimage_tmp="${OUT}/build/genimage-prov.tmp"
  rm -rf "$genimage_tmp"

  local board_dir="${BOARD_BASE_DIR}"

  # Load board meta file for genimage variables
  local meta_file="${board_dir}/meta"
  if [[ -f "$meta_file" ]]; then
    echo "Loading board meta from: $meta_file"
    # shellcheck source=/dev/null
    . "$meta_file"
  else
    echo "WARN: Board meta file not found at $meta_file, using defaults"
    # iHost defaults
    PARTITION_TABLE_TYPE="gpt"
    BOOT_SPL="true"
    BOOTLOADER="uboot"
    KERNEL_FILE="zImage"
    BOOT_SIZE="16M"
    BOOT_SPL_SIZE="16M"
  fi

  # Export all variables required by genimage configs
  # Variables from meta file
  export PARTITION_TABLE_TYPE BOOTLOADER KERNEL_FILE BOOT_SIZE BOOT_SPL BOOT_SPL_SIZE

  # Derived variables
  export BOOT_SPL_TYPE
  BOOT_SPL_TYPE=$(test "$BOOT_SPL" == "true" && echo "spl" || echo "nospl")

  # Size variables for partitions (from hdd-image.sh defaults)
  export BOOTSTATE_SIZE="${BOOTSTATE_SIZE:-8M}"
  export SYSTEM_SIZE="${SYSTEM_SIZE:-300M}"
  export KERNEL_SIZE="${KERNEL_SIZE:-24M}"
  export OVERLAY_SIZE="${OVERLAY_SIZE:-96M}"

  # Provisioning-specific overrides
  export DATA_SIZE="${data_size_mb}M"
  export DISK_SIZE="${prov_disk_size_mb}M"
  export IMAGE_NAME="${GA_IMAGE_BASENAME}_provisioning"
  export GENIMAGE_TMPPATH="$genimage_tmp"

  # Image paths
  export SYSTEM_IMAGE="${OUT}/images/rootfs.erofs"
  export DATA_IMAGE="${OUT}/images/data.ext4"

  # Genimage also needs BINARIES_DIR for images-os.cfg
  export BINARIES_DIR="${OUT}/images"

  echo "Genimage variables:"
  echo "  PARTITION_TABLE_TYPE=$PARTITION_TABLE_TYPE"
  echo "  BOOT_SPL_TYPE=$BOOT_SPL_TYPE"
  echo "  DATA_SIZE=$DATA_SIZE"
  echo "  DISK_SIZE=$DISK_SIZE"
  echo "  IMAGE_NAME=$IMAGE_NAME"

  # Find the genimage config - check multiple possible locations
  local genimage_cfg=""
  for cfg_path in \
    "${HAOS_EXT}/genimage/genimage.cfg" \
    "${BR2EXT_NETBIRD}/genimage/genimage.cfg" \
    "${OUT}/build/genimage.cfg" \
    "${BUILDROOT_DIR}/../buildroot-external/genimage/genimage.cfg" \
    "/build/buildroot-external/genimage/genimage.cfg"
  do
    if [[ -f "$cfg_path" ]]; then
      genimage_cfg="$cfg_path"
      break
    fi
  done

  if [[ -z "$genimage_cfg" ]]; then
    echo "ERROR: Cannot find genimage.cfg in any expected location" >&2
    echo "Searched: ${BR2EXT_NETBIRD}/genimage/, ${OUT}/build/, ${BUILDROOT_DIR}/../buildroot-external/genimage/" >&2
    # Restore original data.ext4 before failing
    rm -f "$orig_data_image"
    if [[ -f "${orig_data_image}.orig" ]]; then
      mv "${orig_data_image}.orig" "$orig_data_image"
    fi
    return 1
  fi

  local genimage_include_dir="$(dirname "$genimage_cfg")"
  echo "Using genimage config: $genimage_cfg"
  echo "Include path: ${board_dir}:${genimage_include_dir}"

  # Debug: verify the config file is actually accessible
  echo "Debug: checking genimage config accessibility..."
  ls -la "$genimage_cfg" || true
  head -5 "$genimage_cfg" || true

  # If the original config path fails, copy it to a local location
  local local_genimage_cfg="${OUT}/build/genimage-prov.cfg"
  if ! head -1 "$genimage_cfg" &>/dev/null; then
    echo "WARN: Cannot read $genimage_cfg directly, this may cause genimage to fail"
  fi

  # Copy config and all includes to a temporary location to ensure genimage can access them
  local local_genimage_dir="${OUT}/build/genimage-configs"
  rm -rf "$local_genimage_dir"
  mkdir -p "$local_genimage_dir"

  # Copy all genimage configs from the include directories (except main genimage.cfg)
  cp -v "${genimage_include_dir}"/*.cfg "$local_genimage_dir/" 2>/dev/null || true
  cp -v "${board_dir}"/*.cfg "$local_genimage_dir/" 2>/dev/null || true

  # Create a custom genimage config for provisioning that ONLY generates .img (no .raucb)
  # The original genimage.cfg includes the raucb which requires signing keys
  local_genimage_cfg="${local_genimage_dir}/genimage-provisioning.cfg"
  cat > "$local_genimage_cfg" <<'GENIMAGE_EOF'
include("images-os.cfg")

image "${IMAGE_NAME}.img" {
	size = "${DISK_SIZE:-2G}"

	include("hdimage-${PARTITION_TABLE_TYPE}.cfg")

	include("partition-spl-${BOOT_SPL_TYPE}.cfg")

	include("partitions-os-${PARTITION_TABLE_TYPE}.cfg")
}
GENIMAGE_EOF

  # Verify copied files
  echo "Copied genimage configs:"
  ls -la "$local_genimage_dir/"

  echo "Custom provisioning genimage config:"
  cat "$local_genimage_cfg"

  echo "Running genimage with provisioning config: $local_genimage_cfg"
  echo "Working directory for genimage: $local_genimage_dir"

  # Run genimage from the config directory to ensure relative includes work
  (
    cd "$local_genimage_dir"
    genimage \
      --rootpath "$(mktemp -d)" \
      --inputpath "${OUT}/images" \
      --outputpath "${OUT}/images" \
      --includepath "." \
      --config "genimage-provisioning.cfg"
  )

  # Compress the provisioning image
  if [[ -f "${prov_img}" ]]; then
    echo "Compressing provisioning image..."
    xz -3 -T0 "${prov_img}"
    echo "Created: ${prov_img}.xz"
  fi

  # Restore original data.ext4
  rm -f "$orig_data_image"
  if [[ -f "${orig_data_image}.orig" ]]; then
    mv "${orig_data_image}.orig" "$orig_data_image"
  fi

  # Cleanup
  rm -rf "$prov_data_dir" "$genimage_tmp"

  echo "=== Provisioning image created ==="
}

# -----------------------------------------------------------------------------
# License/legal-info archiving
# -----------------------------------------------------------------------------

archive_legal_info() {
  echo "=== Archiving Buildroot legal-info (licenses) ==="

  local legal_dir="${OUT}/legal-info"
  local archive_dir="${OUT}/images/legal-info"

  # Regenerate on EVERY bake. A reused output tree (update/partial/kernel) used to keep
  # whatever directory an earlier bake left behind, so the archive described the packages of
  # that bake, not of this image (a legal-info from 2026-11-12 shipped in later bakes).
  # Removing it first also means a failed generation leaves NO legal-info rather than a stale one.
  rm -rf "$legal_dir" "$archive_dir"
  echo "Generating Buildroot legal-info..."
  local _lrc=0
  make -C "$BUILDROOT_DIR" O="$OUT" BR2_EXTERNAL="$BR2_EXTERNAL_PATH" legal-info || _lrc=$?
  # rc/final: fatal; dev: loud warning (scripts/lib/legal-info.sh, tests/gates/legal_info)
  ga_legal_info_verdict "$GA_RELEASE" "$_lrc" "$legal_dir/manifest.csv" || return 1
  [[ "$_lrc" == 0 && -d "$legal_dir" ]] || return 0

  # Create compressed archive of legal-info
  mkdir -p "$archive_dir"

  # Copy manifest files (small, useful for quick reference)
  for manifest in "$legal_dir"/*.csv "$legal_dir"/*.html "$legal_dir"/host-manifest.* "$legal_dir"/manifest.*; do
    [[ -f "$manifest" ]] && cp -v "$manifest" "$archive_dir/"
  done

  # Create compressed tarball of full legal-info (licenses + sources can be large)
  local legal_tarball="${archive_dir}/legal-info-full.tar.xz"
  echo "Creating legal-info archive: $legal_tarball"
  tar -C "$OUT" -cJf "$legal_tarball" legal-info/

  # Generate license summary
  local license_summary="${archive_dir}/LICENSE-SUMMARY.txt"
  {
    echo "=========================================="
    echo "License Summary for GA Build ${GA_BUILD_TIMESTAMP}"
    echo "=========================================="
    echo "Generated: $(date '+%Y-%m-%d %H:%M:%S')"
    echo ""

    if [[ -f "$legal_dir/manifest.csv" ]]; then
      echo "=== Package License Overview ==="
      echo ""
      # Extract unique licenses from manifest
      echo "Licenses used:"
      tail -n +2 "$legal_dir/manifest.csv" | cut -d',' -f5 | sort -u | grep -v '^$' | while read -r lic; do
        local count
        count="$(grep -c ",$lic," "$legal_dir/manifest.csv" 2>/dev/null || echo "0")"
        echo "  $lic: $count package(s)"
      done
      echo ""
      echo "Total packages: $(tail -n +2 "$legal_dir/manifest.csv" | wc -l)"
    fi

    if [[ -f "$legal_dir/host-manifest.csv" ]]; then
      echo ""
      echo "=== Host Tools License Overview ==="
      echo "Total host packages: $(tail -n +2 "$legal_dir/host-manifest.csv" | wc -l)"
    fi
  } > "$license_summary"

  echo "License summary created: $license_summary"

  # Also copy to target for runtime inspection

  echo "=== Legal-info archiving complete ==="
  ls -la "$archive_dir"
}

# -----------------------------------------------------------------------------
# Build logging
# -----------------------------------------------------------------------------

# Global build log file path
BUILD_LOG="${OUT}/images/build.log"

# Start build logging - call this at the beginning of build
start_build_log() {
  mkdir -p "$(dirname "$BUILD_LOG")"

  {
    echo "=========================================="
    echo "GA Build Log"
    echo "=========================================="
    echo "Build ID:     ${GA_BUILD_TIMESTAMP}"
    echo "Start time:   $(date '+%Y-%m-%d %H:%M:%S')"
    echo "Mode:         ${MODE}"
    echo "Defconfig:    ${DEFCONFIG:-ga_ihost_full_defconfig}"
    echo "Host:         $(hostname)"
    echo "User:         $(whoami)"
    echo "PWD:          $(pwd)"
    echo ""
    echo "=== Environment ==="
    echo "BOARD=$BOARD"
    echo "HAOS_EXT=$HAOS_EXT"
    echo "BUILDROOT_DIR=$BUILDROOT_DIR"
    echo "BR2EXT_IHOST=$BR2EXT_IHOST"
    echo "BR2EXT_NETBIRD=$BR2EXT_NETBIRD"
    echo "OUT=$OUT"
    echo "NETBIRD_TAG=$NETBIRD_TAG"
    echo ""
    echo "=== System Info ==="
    echo "Kernel: $(uname -a)"
    echo "CPUs: $(nproc)"
    echo "Memory: $(free -h 2>/dev/null | grep Mem || echo 'unknown')"
    echo "Disk: $(df -h "$OUT" 2>/dev/null | tail -1 || echo 'unknown')"
    echo ""
    echo "=== Build Output ==="
  } > "$BUILD_LOG"

  echo "Build log started: $BUILD_LOG"
}

# Log a build step with timestamp
log_build_step() {
  local step="$1"
  local status="${2:-started}"

  {
    echo ""
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] === $step ($status) ==="
  } >> "$BUILD_LOG"
}

# Finalize build log
finalize_build_log() {
  local exit_code="${1:-0}"

  {
    echo ""
    echo "=========================================="
    echo "Build finished"
    echo "=========================================="
    echo "End time:   $(date '+%Y-%m-%d %H:%M:%S')"
    echo "Exit code:  $exit_code"
    echo ""
    echo "=== Final disk usage ==="
    du -sh "$OUT"/* 2>/dev/null | head -20 || true
    echo ""
    echo "=== Output images ==="
    ls -la "${OUT}/images/"*.img.xz "${OUT}/images/"*.raucb 2>/dev/null || true
  } >> "$BUILD_LOG"

  # Create compressed copy
  if [[ -f "$BUILD_LOG" ]]; then
    xz -k -9 "$BUILD_LOG" 2>/dev/null || gzip -k -9 "$BUILD_LOG" 2>/dev/null || true
  fi

  echo "Build log finalized: $BUILD_LOG"
}

# Wrapper to run a command and log its output
run_logged() {
  local step_name="$1"
  shift

  log_build_step "$step_name" "started"

  # Run command, tee output to both console and log
  if "$@" 2>&1 | tee -a "$BUILD_LOG"; then
    log_build_step "$step_name" "completed"
    return 0
  else
    local rc=$?
    log_build_step "$step_name" "FAILED (exit code: $rc)"
    return $rc
  fi
}

# -----------------------------------------------------------------------------
# Build flow
# -----------------------------------------------------------------------------
cd "$BUILDROOT_DIR"

# Fail closed unless ota/rel-ca.pem is the pinned OTA root. Never auto-create it.
require_base_ca

# Pre-flight: verify all container images exist in registries AND that the
# vibe_addons store versions are in lock-step with addon-images.json before
# building. Runs on full, partial AND update: the addon-images.json pins DO
# change on incremental builds, and a version mismatch there ships a device
# onto the wrong addon version silently (the 0.23.0 converge no-op and the
# 0.23.2 near-miss both slipped through while `update` could skip this). Only
# `kernel` skips it — it does not touch the add-on images. Set
# GA_SKIP_IMAGE_CHECK=1 to bypass when you KNOW the registry is fine but
# transiently unreachable.
if [[ "$MODE" == "full" || "$MODE" == "partial" || "$MODE" == "update" ]]; then
  if [[ "${GA_SKIP_IMAGE_CHECK:-0}" == "1" ]]; then
    echo ""
    echo "=== Pre-flight image check SKIPPED (GA_SKIP_IMAGE_CHECK=1) ==="
    echo ""
  else
    echo ""
    echo "=== Pre-flight: checking container image availability + vibe_addons lock-step ==="
    if [[ -f "${SCRIPT_DIR}/check-images.sh" ]]; then
      set +e
      # STRICT here and only here. An add-on source repo that has just merged a
      # bump legitimately leads the pin until its image finishes publishing, so
      # source drift is advisory in the PR check — but a build turns this tree
      # into an image someone flashes, and shipping a pin that is behind its
      # source is how five ga_manager releases became undeliverable
      # (2026-07-29). Override with GA_SOURCE_DRIFT_STRICT=0 for a deliberate
      # build of an older pin.
      # GA_BOARD: the pre-flight reads THIS board's pin file, arch and machine (Odoo #1617); without
      # it the DSGW-210 bake was checked as an iHost armv7 one and its aarch64 images were never looked at.
      GA_BOARD="$BOARD" GA_SOURCE_DRIFT_STRICT="${GA_SOURCE_DRIFT_STRICT:-1}" "${SCRIPT_DIR}/check-images.sh"
      _img_rc=$?
      set -e
      case "$_img_rc" in
        0)
          echo "Pre-flight passed."
          ;;
        2)
          # Not verified, for one of two reasons check-images.sh names per image:
          # AUTH = no registry credential (since 2026-07-29 the ga_manager packages
          # are private; the builder pulls them via /root/.docker/config.json, and
          # the build would fail later at `skopeo copy`, just 20 minutes deeper in),
          # or UNREACHABLE = the channel host or registry did not answer after the
          # retries (2026-12-27: HTTP 503). Stop here either way, and name both.
          echo "ERROR: Pre-flight could not verify every image (check-images.sh exit 2). See the lines above:" >&2
          echo "  UNREACHABLE: the registry or channel host is not reachable. Nothing to publish or bump, re-run later." >&2
          echo "  AUTH: missing registry login, the build would fail later at skopeo copy. Log in first:" >&2
          echo "    skopeo login ghcr.io -u <user> -p <read:packages token>" >&2
          echo "  Run: ./scripts/check-images.sh   (for details)" >&2
          exit 1
          ;;
        *)
          echo "ERROR: Pre-flight image check failed. Fix missing images / version drift before building." >&2
          echo "  Run: ./scripts/check-images.sh   (for details)" >&2
          echo "  Or set GA_SKIP_IMAGE_CHECK=1 if the registry is only transiently unreachable." >&2
          exit 1
          ;;
      esac
    else
      echo "WARNING: check-images.sh not found, skipping pre-flight image check."
    fi
    echo ""
  fi
fi

# The Go version every Go package in this build must be compiled with — read
# from buildroot's source pin, never from the build output.
GO_EXPECTED="$(ga_go_expected_version "$BUILDROOT_DIR" "$BR2EXT_NETBIRD")" || {
  echo "ERROR: cannot read GO_VERSION from ${BUILDROOT_DIR}/package/go/go.mk" >&2
  exit 1
}
# What ga_build.sh records per output tree: the Go version AND the vendored-module
# floors (buildroot-external/go-modfloor.mk), so a changed floor also dircleans the
# Go packages on a reused tree (scripts/lib/go-toolchain.sh ga_go_stamp_id).
GO_STAMP="$(ga_go_stamp_id "$GO_EXPECTED" "$BR2EXT_NETBIRD")" || {
  echo "ERROR: cannot build the Go inputs stamp (go-modfloor.mk/.sum or scripts/go-modbump.sh missing under ${BR2EXT_NETBIRD})" >&2
  exit 1
}

# 1) Configure
if [[ "$MODE" == "full" ]]; then
  rm -rf "$OUT"
  make O="$OUT" BR2_EXTERNAL="$BR2_EXTERNAL_PATH" "$DEFCONFIG"

elif [[ "$MODE" == "partial" ]]; then
  make O="$OUT" BR2_EXTERNAL="$BR2_EXTERNAL_PATH" "$DEFCONFIG"
  ga_go_rebuild_if_toolchain_changed "$OUT" "$BR2_EXTERNAL_PATH" "$GO_STAMP"
  ga_pkg_inputs_rebuild_if_changed "$OUT" "$BR2_EXTERNAL_PATH" "${BR2EXT_NETBIRD}/patches" || exit 1
  ga_pkg_inputs_kernel_rebuild_if_changed "$OUT" "$BR2_EXTERNAL_PATH" || exit 1
  ga_pkg_inputs_uboot_rebuild_if_changed "$OUT" "$BR2_EXTERNAL_PATH" || exit 1
  make O="$OUT" BR2_EXTERNAL="$BR2_EXTERNAL_PATH" linux-dirclean hassio-dirclean

elif [[ "$MODE" == "kernel" ]]; then
  make O="$OUT" BR2_EXTERNAL="$BR2_EXTERNAL_PATH" "$DEFCONFIG"
  ga_go_rebuild_if_toolchain_changed "$OUT" "$BR2_EXTERNAL_PATH" "$GO_STAMP"
  ga_pkg_inputs_rebuild_if_changed "$OUT" "$BR2_EXTERNAL_PATH" "${BR2EXT_NETBIRD}/patches" || exit 1
  ga_pkg_inputs_kernel_rebuild_if_changed "$OUT" "$BR2_EXTERNAL_PATH" || exit 1
  ga_pkg_inputs_uboot_rebuild_if_changed "$OUT" "$BR2_EXTERNAL_PATH" || exit 1
  make O="$OUT" BR2_EXTERNAL="$BR2_EXTERNAL_PATH" linux-dirclean

elif [[ "$MODE" == "update" ]]; then
  make O="$OUT" BR2_EXTERNAL="$BR2_EXTERNAL_PATH" "$DEFCONFIG"
  # Buildroot does not recompile a package when host-go changes. BOSv1.5.0-rc4
  # shipped netbird, os-agent and runc built with go1.26.5 although #710 had
  # moved buildroot to go1.26.8: their build dirs were simply reused. Dirclean
  # every host-go package when the toolchain that built them is not the one
  # buildroot pins now (scripts/lib/go-toolchain.sh; checked by GOTC-03).
  ga_go_rebuild_if_toolchain_changed "$OUT" "$BR2_EXTERNAL_PATH" "$GO_STAMP"
  # Same for the patches and configure options WE carry for buildroot packages
  # (libglib2, xz: buildroot-external/patches/; fluent-bit: its plugin switches).
  # Buildroot tracks neither (scripts/lib/pkg-inputs.sh).
  ga_pkg_inputs_rebuild_if_changed "$OUT" "$BR2_EXTERNAL_PATH" "${BR2EXT_NETBIRD}/patches" || exit 1
  ga_pkg_inputs_kernel_rebuild_if_changed "$OUT" "$BR2_EXTERNAL_PATH" || exit 1
  ga_pkg_inputs_uboot_rebuild_if_changed "$OUT" "$BR2_EXTERNAL_PATH" || exit 1
  # Force rebuild of GA config packages so changed configs/services are picked up
  # (Buildroot doesn't track overlay/config file changes as package dependencies)
  make O="$OUT" BR2_EXTERNAL="$BR2_EXTERNAL_PATH" \
    telegraf-dirclean fluent-bit-config-dirclean 2>/dev/null || true
  # Rebuild target/ from the per-package build dirs on EVERY update build.
  #
  # An incremental Buildroot run only ever ADDS to target/: a package removed
  # from the defconfig keeps its installed files (nothing owns their removal),
  # and the rootfs overlay is rsync'ed WITHOUT --delete, so a file deleted from
  # the overlay stays in the image too. Both are invisible to a green build.
  # Measured 2026-09-22 on the rc47 bake: the defconfig had dropped dropbear
  # and gesftpserver for OpenSSH, .config carried no BR2_PACKAGE_DROPBEAR, and
  # target/ still held /usr/sbin/dropbear, etc-dropbear.mount and the dropbear
  # unit drop-in next to sshd — caught only because SSH-05/SSH-08 assert the
  # server set. Deleting the target-install stamps makes Buildroot re-run the
  # install step of every package from its finished build dir (no configure,
  # no compile — minutes), then re-apply skeleton, overlay and finalize onto an
  # empty target/. `full` gets this for free from its rm -rf "$OUT".
  if [[ -d "$OUT/target" ]]; then
    echo "update: rebuilding target/ from build dirs (removed packages and deleted overlay files do not survive)"
    rm -rf "$OUT/target"
    find "$OUT/build" -maxdepth 2 -name .stamp_target_installed -delete
  fi
  # Force hassio to re-check container image digests from registry
  # Without this, Buildroot skips the fetch step and uses stale cached tars
  # (same Docker tag can have new content after a Core/Frontend rebuild)
  #
  # .stamp_configured BELONGS IN THIS LIST, and its absence cost a release.
  #
  # HASSIO_CONFIGURE_CMDS is where version.json is written:
  #     curl {HASSIO_VERSION_URL}{channel}.json | jq '.core = …' > $(@D)/version.json
  # and that file is the ONLY carrier of the channel-resolved Supervisor, Core
  # and plugin versions into the image. Buildroot guards CONFIGURE_CMDS with
  # $(@D)/.stamp_configured (package/pkg-generic.mk, $(2)_TARGET_CONFIGURE), so
  # on any tree that already has one, configure never re-runs and yesterday's
  # version.json — yesterday's CHANNEL — is reused verbatim.
  #
  # Measured on BOSv1.3.0-rc6, 2026-08-24: the defconfig selected
  # BR2_PACKAGE_HASSIO_CHANNEL_BETA and ga_output/.config carried it, but the
  # build reused a version.json dated 2026-08-20 saying "channel": "stable".
  # The image shipped the stable component set (supervisor 2025.11.4.6,
  # upstream armv7-hassio-dns 2025.08.0, cli 2025.10.0) while its own
  # updater.json declared beta — because the channel string reaching
  # create-data-partition.sh comes straight from make and DID follow the
  # defconfig. Two channel paths, one cached and one live, and nothing compared
  # them. Unblocked by deleting the tree on the builder by hand.
  #
  # Second-order: hassio.mk's own version.json validation (the latest/registry/
  # supervisor-pin block) also lives inside CONFIGURE_CMDS, so on a reused tree
  # it does not run either. A check that is skipped reads exactly like a check
  # that passed.
  #
  # Cost of adding it: one curl + one jq. The extracted source is a local rsync
  # (HASSIO_SITE_METHOD = local), the container tars live in HASSIO_DL_DIR, and
  # the build/install stamps below are dropped on every update build anyway.
  rm -f "${OUT}/build/hassio-1.0.0/.stamp_configured" \
        "${OUT}/build/hassio-1.0.0/.stamp_built" \
        "${OUT}/build/hassio-1.0.0/.stamp_images_installed" \
        "${OUT}/build/hassio-1.0.0/.stamp_installed" \
        "${OUT}/build/hassio-1.0.0/.stamp_target_installed" 2>/dev/null || true
  # Clean old container tars to avoid disk bloat (stale digests accumulate)
  rm -rf "${OUT}/build/hassio-1.0.0/images" 2>/dev/null || true
  echo "Cleared hassio stamps (incl. .stamp_configured, so version.json is refetched"
  echo "for the channel the defconfig declares) + old container tars"

else
  ga_build_usage >&2
  exit 1
fi

# Initialize build logging (after configure, so $OUT/images/ survives rm -rf in full mode)
start_build_log
log_build_step "Configure ($MODE mode)" "completed"

# 1b) Clean-bake guards (scripts/check-clean-bake.sh; fixtures tests/gates/clean_bake). A reused
#     output tree must not carry inputs generated from an older source than the one in the tree.
CLEAN_BAKE="${SCRIPT_DIR}/check-clean-bake.sh"
ga_clean_bake() {   # ARGS... ; exit 1 (finding) and exit 2 (could not run) both stop the bake
  local rc
  "$CLEAN_BAKE" "$@" 2>&1 | tee -a "$BUILD_LOG"
  rc=${PIPESTATUS[0]}
  if (( rc != 0 )); then
    echo "ERROR: clean-bake check '$*' failed (exit ${rc}) -- see above" >&2
    exit 1
  fi
}
log_build_step "Clean-bake guards (patch dirs, boot.scr)"
# An empty / patch-less patches/<pkg>/<version>/ makes Buildroot skip the parent directory's patches.
ga_clean_bake patchdirs --out "$OUT"
# boot.scr is generated by host-uboot-tools only when THAT package is built; an update bake that
# only changed uboot-boot.ush reused the old one (stale since 2026-11-12 until removed by hand).
# Rebuild it when it no longer embeds the current source; the post-build check below is the proof.
if [[ "$MODE" != "full" ]]; then
  "$CLEAN_BAKE" bootscr --out "$OUT" >/dev/null 2>&1
  case $? in
    0) ;;
    1) echo "WARNING: ${OUT}/images/boot.scr is older than its uboot-boot.ush source -- rebuilding host-uboot-tools" >&2
       rm -f "${OUT}/images/boot.scr"
       make O="$OUT" BR2_EXTERNAL="$BR2_EXTERNAL_PATH" host-uboot-tools-rebuild 2>&1 | tee -a "$BUILD_LOG"
       [[ "${PIPESTATUS[0]}" -eq 0 ]] || { echo "ERROR: host-uboot-tools rebuild failed" >&2; exit 1; } ;;
    *) echo "ERROR: boot.scr freshness check could not run" >&2; exit 1 ;;
  esac
fi

# 2) Build full system (including NetBird via Buildroot golang-package)
log_build_step "Buildroot main build"
make O="$OUT" BR2_EXTERNAL="$BR2_EXTERNAL_PATH" "${MAKE_OVERRIDES[@]}" -j"$(nproc)" 2>&1 | tee -a "$BUILD_LOG"
# Only a successful build may record which Go toolchain built the Go packages.
ga_go_record_toolchain "$OUT" "$GO_STAMP"
ga_pkg_inputs_record "$OUT" "$BR2_EXTERNAL_PATH" "${BR2EXT_NETBIRD}/patches"
ga_pkg_inputs_kernel_record "$OUT" || exit 1
ga_pkg_inputs_uboot_record "$OUT" "$BR2_EXTERNAL_PATH" || exit 1

# 2a) The bootloader that goes into the bundle is the one the repo says it is (Odoo #1277, ADR-0047):
#     its sha256 is a per-board constant (<board dir>/uboot-rockchip.sha256). A stale tree (the pin, a
#     patch, a fragment or a blob changed and U-Boot was not rebuilt) or a bootloader that really
#     changed fails HERE, before any image is made; the message says which.
log_build_step "Bootloader hash check"
"${SCRIPT_DIR}/check-bootloader-hash.sh" --out "$OUT" --expected "${BOARD_BASE_DIR}/uboot-rockchip.sha256" \
  --pin-file "${BR2EXT_IHOST}/external.mk" --pin-file "${BR2EXT_NETBIRD}/uboot-reproducible.mk" 2>&1 | tee -a "$BUILD_LOG"
[[ "${PIPESTATUS[0]}" -eq 0 ]] || { echo "ERROR: the bootloader hash check failed -- see above" >&2; exit 1; }

# 3) Inject build ID and regenerate final artifacts
log_build_step "Write build ID"
write_build_id_into_target

# 3a) Resolve frontend version from core image labels and stamp into rootfs
log_build_step "Resolve frontend version"
resolve_frontend_version
stamp_frontend_version_into_target

# boot.scr in images/ must embed the CURRENT uboot-boot.ush (a missing one is a failure here).
log_build_step "boot.scr freshness"
ga_clean_bake bootscr --out "$OUT" --require

log_build_step "Verify outputs"
verify_outputs
log_build_step "Rebuild artifacts"
rebuild_artifacts

# The rootfs must fit the smallest system slot it can land in (fresh HAOS 18.x
# images: 256 MiB), with a margin. Pinned limit, exactly one rootfs image.
log_build_step "Rootfs size gate"
"${SCRIPT_DIR}/check-rootfs-size.sh" "${OUT}/images" 2>&1 | tee -a "$BUILD_LOG"
[[ "${PIPESTATUS[0]}" -eq 0 ]] || { echo "ERROR: rootfs size gate failed (see above)" >&2; exit 1; }

# 6) Rename images with ga-build-id timestamp suffix
log_build_step "Rename images"
rename_images_with_build_id

# 6b) The FINISHED artifacts carry the bootloader the repo pins (Odoo #1277, ADR-0047): the bundle manifest's
#     [image.spl] sha256, spl.img in the bundle and bytes [32 KiB, 16 MiB) of the disk image must equal one pinned
#     sha256 of spl.img per board (<board dir>/spl-img.sha256). Runs in EVERY mode (this flow is linear); a
#     missing bundle, image or constant is a failure, never a pass.
log_build_step "Shipped bootloader check (bundle + image)"
"${SCRIPT_DIR}/check-bootloader-shipped.sh" --expected "${BOARD_BASE_DIR}/spl-img.sha256" \
  --bundle "${GA_IMAGE_BASENAME}.raucb" --image "$( [[ -f "${GA_IMAGE_BASENAME}.img.xz" ]] && echo "${GA_IMAGE_BASENAME}.img.xz" || echo "${GA_IMAGE_BASENAME}.img" )" \
  --unsquashfs "${OUT}/host/bin/unsquashfs" --work "${OUT}/build/shipped-bootloader-check" 2>&1 | tee -a "$BUILD_LOG"
[[ "${PIPESTATUS[0]}" -eq 0 ]] || { echo "ERROR: the shipped bootloader check failed -- see above" >&2; exit 1; }

# 6a) Verify /etc/ga-release was actually stamped with what we resolved
log_build_step "Post-bake assertion: /etc/ga-release stamped"
assert_ga_release_stamped

# --- Post-build artifacts and gates — on EVERY build (ADR-0027 D9) ---
# There used to be a dev branch that skipped all of this, including the gates.
# A bake may skip artefacts, never a gate (D11); the only optional artefact left
# here is the provisioning image.
# 7) Create provisioning image (factory image with embedded .img.xz)
#    Disabled by default — enable with GA_PROVISIONING=true
if [[ "${GA_PROVISIONING:-false}" == "true" ]]; then
  log_build_step "Ensure genimage"
  ensure_host_genimage
  log_build_step "Create provisioning image"
  create_provisioning_image
  # the factory image carries the same bootloader at 32 KiB (only checked when it is a plain or xz image here)
  for _prov in "${GA_IMAGE_BASENAME}_provisioning.img.xz" "${GA_IMAGE_BASENAME}_provisioning.img"; do
    [[ -f "$_prov" ]] || continue
    "${SCRIPT_DIR}/check-bootloader-shipped.sh" --expected "${BOARD_BASE_DIR}/spl-img.sha256" --bundle "${GA_IMAGE_BASENAME}.raucb" \
      --image "$_prov" --unsquashfs "${OUT}/host/bin/unsquashfs" --work "${OUT}/build/shipped-bootloader-check" 2>&1 | tee -a "$BUILD_LOG"
    [[ "${PIPESTATUS[0]}" -eq 0 ]] || { echo "ERROR: the shipped bootloader check failed for ${_prov} -- see above" >&2; exit 1; }
    break
  done
else
  echo "Skipping provisioning image (set GA_PROVISIONING=true to enable)"
fi

# 8) Archive build configurations and pin all sources
log_build_step "Archive build configs"
archive_build_configs

# 9) Archive legal-info (licenses) — always (the skip flag is D11 step 1)
log_build_step "Archive legal-info"
archive_legal_info

# ga_cve_enforcement — the ONE flag that decides whether an OS-level D1 policy
# block stops the bake (scripts/cve-enforcement.conf). Prints report|block.
# Anything else is an error: a flag the build cannot read must not silently
# mean either value.
ga_cve_enforcement() {
  local conf="${SCRIPT_DIR:-/build/scripts}/cve-enforcement.conf" v
  v="$(sed -nE 's/^OS_CVE_ENFORCEMENT=([a-z]+)[[:space:]]*$/\1/p' "$conf" 2>/dev/null | tail -n1)"
  case "$v" in
    report|block) echo "$v" ;;
    *) echo "ERROR: ${conf}: OS_CVE_ENFORCEMENT is '${v}' (want report|block)" >&2; return 1 ;;
  esac
}

# ga_cve_enforce <what> <rc> <report-file> — called when a scan exited 1 (the
# D1 policy blocks). Stops the bake under `block`; under `report` prints a
# banner nobody can mistake for a pass and appends it to the scan report.
ga_cve_enforce() {
  local what="$1" rc="$2" report="$3" mode
  mode="$(ga_cve_enforcement)" || exit 1
  if [[ "$mode" == "block" ]]; then
    echo "ERROR: ${what}: policy block (D1: a CRITICAL with a fix, or U-Boot older than the bootloader version policy) — refusing to build the image"
    echo "       Bump the package/bootloader, or add a time-boxed entry (owner, reason, <= 30 days) to .cve-allowlist. See ${report}"
    exit 1
  fi
  {
    echo ""
    echo "################################################################################"
    echo "# D1 WOULD BLOCK — ${what}: a CRITICAL with a fix, or U-Boot past the bootloader age limit (scan exit ${rc})."
    echo "# NOT stopping the bake: scripts/cve-enforcement.conf says OS_CVE_ENFORCEMENT=report"
    echo "# (BOSv1.5.0). Under 'block' this image would not have been built. See ${report}"
    echo "################################################################################"
  } | tee -a "$report"
}

# 10) Generate Software Bill of Materials (SBOM)
log_build_step "Generate SBOM"
# NO `|| true` on this pipeline — it would make `true` the last command and
# RESET PIPESTATUS to (0), masking a failed generation (same trap as the CVE
# scan below). `set +e` survives a non-zero exit while keeping PIPESTATUS.
set +e
generate_sbom 2>&1 | tee -a "$BUILD_LOG"
_sbom_rc=${PIPESTATUS[0]}
set -e
# Fail-closed, asserted on the ARTIFACT (not the pipe's exit): every image
# must carry a CycloneDX SBOM with real coverage (#772).
assert_prod_sbom "$_sbom_rc"

# 10b) File the release evidence — only now do MANIFEST.txt, source-pins.json,
# sbom-containers.json, sbom-cyclonedx.json and LICENSE-SUMMARY.txt all exist.
log_build_step "Collect release evidence"
collect_build_evidence

# 11) CVE scan of SBOM — coverage-verified, fail-closed
#
# Delegated to scripts/scan-cves.sh so the coverage assertion lives in ONE
# place. Until 2026-07-28 this step ran trivy directly and printed "CVE scan
# complete" while scanning 0 of 208 OS packages (trivy has no matcher for
# `family="buildroot"`), and the empty report was shipped as release evidence.
# A scan without coverage now exits 2 and fails the build — the same
# fail-closed rule as the root password (#239).
# The private allowlist (entries naming findings we ship stay out of this
# public repository): the ops bake places it next to the tree, untracked and
# git-ignored (.gitignore), so it never dirties the release provenance. Absent
# = nothing suppressed by it; scan-cves.sh says so in the report.
GA_CVE_ALLOWLIST_PRIVATE="${SCRIPT_DIR%/scripts}/.cve-allowlist.private"
mkdir -p "${OUT}/images/reports"
if command -v trivy &>/dev/null && [[ -f "${OUT}/images/sbom-cyclonedx.json" ]]; then
  log_build_step "CVE scan (SBOM)"
  # Trivy doesn't support CycloneDX component type "firmware" — patch to "operating-system"
  if command -v jq &>/dev/null; then
    jq '(.metadata.component.type) = "operating-system"' "${OUT}/images/sbom-cyclonedx.json" \
      > "${OUT}/images/sbom-cyclonedx.json.tmp" 2>/dev/null \
      && mv "${OUT}/images/sbom-cyclonedx.json.tmp" "${OUT}/images/sbom-cyclonedx.json"
  else
    sed -i 's/"type": "firmware"/"type": "operating-system"/' "${OUT}/images/sbom-cyclonedx.json"
  fi
  echo "Scanning SBOM for CRITICAL/HIGH vulnerabilities..."
  _cve_rc=0
  # --strict is passed HERE, at the call site: scan-cves.sh defaults to
  # report-only for ad-hoc use, and the build must not depend on an ambient
  # variable to arm its gate (CVE-SCAN-06 asserts this flag is present).
  #
  # NO `|| true` on this pipeline: appending it makes `true` the last executed
  # command, which RESETS PIPESTATUS to (0) — so `_cve_rc` read 0 even when
  # scan-cves.sh exited 2, and the abort below never fired. Verified live
  # on the 2026-07-28 bake: the log shows "Result: BROKEN SCAN (exit 2)"
  # immediately followed by "CVE scan complete". `set +e` is the correct way
  # to survive a non-zero exit while keeping PIPESTATUS intact.
  set +e
  CVE_ALLOWLIST_PRIVATE="${GA_CVE_ALLOWLIST_PRIVATE:-}" \
  GA_SBOM="${OUT}/images/sbom-cyclonedx.json" \
  OUTPUT_DIR="${OUT}/images/reports" \
  GA_BOARD="$BOARD" \
    "${SCRIPT_DIR:-/build/scripts}/scan-cves.sh" --sbom --strict --package-coverage --severity CRITICAL,HIGH \
      2>&1 | tee "${OUT}/images/reports/cve-scan-sbom.txt"
  _cve_rc=${PIPESTATUS[0]}
  set -e
  # Exit 1 = the D1 policy blocks: a CRITICAL with a fixed upstream version in
  # a shipped userland package (GATE class). Until 2026-10-09 this branch was a
  # plain "found vulnerabilities" echo, so a GATE finding never stopped a bake
  # while docs/CVE-SCANNING-POSTURE.md called it fatal. Whether it stops the
  # bake is now ONE declared flag (scripts/cve-enforcement.conf), not an
  # accident of the call site. Exit 2 (broken) stops every bake, in every mode.
  if [[ "$_cve_rc" -eq 2 ]]; then
    # Broken scan — never report this as clean.
    echo "ERROR: OS CVE scan is BROKEN (no coverage, or a GA-added package without coverage) — refusing to build the image"
    echo "       An empty CVE report must not ship as release evidence. See KB #172."
    exit 1
  elif [[ "$_cve_rc" -eq 0 ]]; then
    echo "CVE scan complete — results in ${OUT}/images/reports/cve-scan-sbom.txt"
  else
    ga_cve_enforce "OS SBOM" "$_cve_rc" "${OUT}/images/reports/cve-scan-sbom.txt"
  fi

  # 11a) Scan the Go binaries of the root filesystem.
  #
  # The SBOM scan above matches packages by CPE, and Buildroot's Go packages
  # carry none NVD uses — so until 2026-10-09 the Go modules of netbird,
  # telegraf, os-agent, runc, docker and containerd were scanned by nothing,
  # so no finding in them could fail a gate. scan-cves.sh --rootfs reads every
  # Go binary's build info, asserts
  # the expected binaries were all evaluated (else exit 2, fatal), and applies
  # D1. Whether a D1 block stops the bake: scripts/cve-enforcement.conf.
  _rfs_report="${OUT}/images/reports/cve-scan-rootfs.txt"
  echo ""
  echo "Scanning the Go binaries of the root filesystem (CRITICAL,HIGH; D1)..."
  set +e
  CVE_ALLOWLIST_PRIVATE="${GA_CVE_ALLOWLIST_PRIVATE:-}" \
  OUTPUT_DIR="${OUT}/images/reports/rootfs" \
  GA_BOARD="$BOARD" \
    "${SCRIPT_DIR:-/build/scripts}/scan-cves.sh" --rootfs "${OUT}/target" --severity CRITICAL,HIGH \
      2>&1 | tee "$_rfs_report"
  _rfs_rc=${PIPESTATUS[0]}
  set -e
  if [[ "$_rfs_rc" -eq 0 ]]; then
    echo "Rootfs Go binary scan complete — results in ${_rfs_report}"
  elif [[ "$_rfs_rc" -eq 1 ]]; then
    ga_cve_enforce "rootfs Go binaries" "$_rfs_rc" "$_rfs_report"
  else
    echo "ERROR: the rootfs Go binary scan is BROKEN (exit ${_rfs_rc}) — an unscanned root filesystem must not ship as scanned"
    exit 1
  fi

  # 11b) Scan the container image tars baked into the data partition — every
  # image that ships, the private GHCR ones included.
  #
  # Delegated to scan-cves.sh --image-tars for the same reason as the SBOM scan
  # above: coverage, the per-image tally and the image policy live in ONE place
  # and are covered by tests/gates/cve-gate/scan-cves-image-policy-fixtures.sh.
  # Until 2026-09-29 this block ran trivy itself and tallied "clean vs with
  # findings" by grepping the CUMULATIVE report file, so every image after the
  # first one with findings was counted as having findings too, and an image
  # trivy evaluated nothing in counted as clean.
  #
  # Policy (D1, 2026-09-29): a CRITICAL finding with a fix available that no
  # time-boxed allowlist entry covers stops the build; HIGH is reported only.
  # The last line of the report stays the one-line summary read further down.
  _cve_images_dir="$(ls -d "${OUT}/build/hassio-"*/images 2>/dev/null | head -n 1 || true)"
  _cve_scan_file="${OUT}/images/reports/cve-scan-containers.txt"
  # A board that declares it bakes NO container image (GA_HASSIO_SKIP_IMAGES
  # covers every key in its external.mk) has nothing to scan. That is accepted
  # only when BOTH sources agree: the board says so AND the build produced no
  # image file. A board that bakes images, or any disagreement, keeps the
  # fail-closed behaviour below ("scanned zero" is a failure, not a pass).
  _none_declared=1
  for _k in supervisor dns audio cli multicast observer core; do board_skips "$_k" || _none_declared=0; done
  if [[ "$_none_declared" == 1 && -z "$(find "${OUT}"/build/hassio-*/images -maxdepth 1 -type f 2>/dev/null | head -n 1)" ]]; then
    echo "NOTICE: board '${BOARD}' declares it bakes no container images (GA_HASSIO_SKIP_IMAGES) and none were baked -- the container image scan has nothing to scan and did NOT run" \
      | tee "$_cve_scan_file"
  elif [[ -d "$_cve_images_dir" ]]; then
    echo ""
    echo "Scanning the baked container images (CRITICAL,HIGH; fixable CRITICAL blocks)..."
    _img_out="${OUT}/images/reports/containers"
    set +e
    CVE_ALLOWLIST_PRIVATE="${GA_CVE_ALLOWLIST_PRIVATE:-}" \
    OUTPUT_DIR="$_img_out" \
      "${SCRIPT_DIR:-/build/scripts}/scan-cves.sh" --image-tars "$_cve_images_dir" --severity CRITICAL,HIGH \
        2>&1 | tee "$_cve_scan_file"
    _img_rc=${PIPESTATUS[0]}
    set -e
    _img_sum="${_img_out}/summary.json"
    printf 'Container image scan: %s clean, %s with findings (%s total), %s fixable CRITICAL blocking\n' \
      "$(jq -r '.images.clean' "$_img_sum" 2>/dev/null || echo '?')" \
      "$(jq -r '.images.with_findings' "$_img_sum" 2>/dev/null || echo '?')" \
      "$(jq -r '.images.total' "$_img_sum" 2>/dev/null || echo '?')" \
      "$(jq -r '.images.blocking' "$_img_sum" 2>/dev/null || echo '?')" | tee -a "$_cve_scan_file"
    if [[ "$_img_rc" -eq 1 ]]; then
      echo "ERROR: a baked container image carries a CRITICAL finding with a fix available — refusing to build the image"
      echo "       Update the image, or add a time-boxed entry (reason, <= 30 days) to .cve-allowlist. See ${_cve_scan_file}"
      exit 1
    elif [[ "$_img_rc" -ne 0 ]]; then
      echo "ERROR: the container image scan is BROKEN (exit ${_img_rc}) — an unscanned image must not ship as scanned"
      exit 1
    fi
  elif [[ "${MODE:-full}" == "kernel" ]]; then
    # A kernel-only rebuild does not produce the data partition; say so loudly.
    echo "WARNING: no baked container images under ${OUT}/build/hassio-*/images (MODE=kernel) — the container image scan did NOT run" \
      | tee "$_cve_scan_file"
  else
    # Every other mode bakes the data partition, so its images must be there to
    # be scanned — no image ships as "scanned" without having been.
    echo "ERROR: no baked container images under ${OUT}/build/hassio-*/images (MODE=${MODE:-full}) — refusing to build an unscanned image" \
      | tee "$_cve_scan_file"
    exit 1
  fi
else
  # Fail closed: no image ships without a scanned SBOM.
  command -v trivy &>/dev/null \
    || { echo "ERROR: trivy not installed — the build cannot skip the CVE scan"; exit 1; }
  echo "ERROR: no SBOM at ${OUT}/images/sbom-cyclonedx.json — every build must produce one"
  exit 1
fi

# 11c) No baked container ships a build toolchain (Odoo #1975; ADR-0044 §2.2 and
# its Amendment 2026-11-12). Same image tars as 11b. The policy file holds the
# mode (report on the 1.6 line: loud ::warning:: + summary row, the bake stays
# green; enforce from BOSv1.7) and the time-boxed allowlist (Core #1965, hmvapp
# #1969). rc 2 = the gate could not inspect the images, fatal in both modes: an
# image that was not inspected must not ship as inspected.
# Self-test: tests/gates/runtime_toolchain/selftest.sh (lint.yml).
_tc_dir="$(ls -d "${OUT}/build/hassio-"*/images 2>/dev/null | head -n 1 || true)"
_tc_report="${OUT}/images/reports/runtime-toolchain.txt"
if [[ -n "$_tc_dir" && -d "$_tc_dir" ]]; then
  echo ""
  echo "Checking the baked container images for a build toolchain..."
  # The board arch picks the manifest if a tar ever holds a multi-arch index.
  _tc_arch="$(sed -n 's/^BR2_PACKAGE_HASSIO_ARCH="\(.*\)"$/\1/p' "${OUT}/.config" 2>/dev/null | head -n 1)"
  set +e
  python3 "${SCRIPT_DIR:-/build/scripts}/check-runtime-toolchain.py" --image-tars "$_tc_dir" \
    --config "${SCRIPT_DIR%/scripts}/.runtime-toolchain-gate" ${_tc_arch:+--arch "$_tc_arch"} \
    --summary-json "${OUT}/images/reports/runtime-toolchain.json" 2>&1 | tee "$_tc_report"
  _tc_rc=${PIPESTATUS[0]}
  set -e
  if [[ "$_tc_rc" -eq 1 ]]; then
    echo "ERROR: a baked container ships a build toolchain that no allowlist entry covers (or its entry expired) — refusing to build the image"
    echo "       Build it in a builder stage, or add a time-boxed entry with a ticket to .runtime-toolchain-gate. See ${_tc_report}"
    exit 1
  elif [[ "$_tc_rc" -ne 0 ]]; then
    echo "ERROR: the runtime toolchain gate is BROKEN (exit ${_tc_rc}) — uninspected images must not ship as inspected"
    exit 1
  fi
else
  echo "NOTICE: no baked container images under ${OUT}/build/hassio-*/images — the runtime toolchain gate did NOT run (MODE=${MODE:-full}, board ${BOARD:-?})" \
    | tee "$_tc_report"
fi

# 11d) Every external command our target scripts call exists in THIS rootfs
# (scripts/check-rootfs-commands.py; `logger` was called by 14 scripts and absent).
# rc 2 = could not judge, as fatal as a missing command.
# Self-test: tests/gates/rootfs_commands/selftest.sh (lint.yml).
echo ""
echo "Checking that every command our scripts call is in the rootfs..."
set +e
python3 "${SCRIPT_DIR:-/build/scripts}/check-rootfs-commands.py" --board "$BOARD" --target "${OUT}/target" 2>&1 \
  | tee "${OUT}/images/reports/rootfs-commands.txt"
_rc_rc=${PIPESTATUS[0]}
set -e
if [[ "$_rc_rc" -ne 0 ]]; then
  echo "ERROR: rootfs command gate exit ${_rc_rc}: add the command to the image, or allow it with a reason in buildroot-external/rootfs-commands.allow"
  exit 1
fi

# Post-build integrity checks
log_build_step "Build integrity checks"
verify_build_integrity

# 11e) The uplink ladder's carrier trigger (NetworkManager dispatcher script, Odoo #2373) needs the whole nm-dispatcher chain in THIS
# image; a missing link would never be noticed on a device (the trigger just does not fire). scripts/check-nm-dispatcher.sh;
# self-test: tests/gates/nm_dispatcher/selftest.sh (lint.yml).
echo ""
echo "Checking the NetworkManager dispatcher chain for the uplink ladder..."
set +e
bash "${SCRIPT_DIR:-/build/scripts}/check-nm-dispatcher.sh" "${OUT}/target" 2>&1 | tee "${OUT}/images/reports/nm-dispatcher.txt"
_nd_rc=${PIPESTATUS[0]}
set -e
if [[ "$_nd_rc" -ne 0 ]]; then
  echo "ERROR: NetworkManager dispatcher gate exit ${_nd_rc}: the uplink ladder would not start on a pulled cable"
  exit 1
fi

# RAUC keyring audit — assert the trust anchors that actually landed in the
# image, not the ones rauc.sh intended to put there.
#
# Fail-closed on every build, same rule as the root password (#239) and the CVE scan
# coverage assertion. A wrong keyring is expensive to repair: /etc/rauc is not
# overlay-backed, and `rauc install` verifies against the keyring the device
# already runs — so the supported update path is precisely what a bad keyring
# blocks. What is left is a manual raw write to the inactive slot over SSH,
# once per device (docs/RAUC-KEYRING.md). Exit 2 means the audit could not run
# at all and is fatal everywhere; a green build must never be able to mean
# "not checked". [Odoo #624]
keyring_audit="${SCRIPT_DIR}/verify-rauc-keyring.sh"
if [[ -x "$keyring_audit" ]]; then
  log_build_step "RAUC keyring audit"
  set +e
  REPO_ROOT="${SCRIPT_DIR%/scripts}" "$keyring_audit" "$OUT" 2>&1 | tee -a "$BUILD_LOG"
  _kr_rc=${PIPESTATUS[0]}
  set -e
  if (( _kr_rc == 2 )); then
    echo "ERROR: RAUC keyring audit could not run (exit 2) — refusing to ship an unverified trust set"
    exit 1
  elif (( _kr_rc != 0 )); then
    echo "ERROR: RAUC keyring audit found a trust-anchor problem — the image must not ship it"
    exit 1
  fi
else
  echo "ERROR: ${keyring_audit} missing or not executable — the keyring trust set would ship unverified"
  exit 1
fi

# Run build-time test suite if available
build_tests="/build/tests/ga_tests/run_build_tests.sh"
if [[ -x "$build_tests" ]]; then
  log_build_step "Build-time test suite"
  GA_BOARD="$BOARD" "$build_tests" "$OUT" 2>&1 | tee -a "$BUILD_LOG"
else
  echo "Build test suite not found at $build_tests (skipping)"
fi

# Finalize build log
finalize_build_log 0

cat <<'BANNER'

  ____  _   _ ___ _     ____    ____  _   _  ____ ____ _____ ____ ____
 | __ )| | | |_ _| |   |  _ \  / ___|| | | |/ ___/ ___| ____/ ___/ ___|
 |  _ \| | | || || |   | | | | \___ \| | | | |  | |   |  _| \___ \___ \
 | |_) | |_| || || |___| |_| |  ___) | |_| | |__| |___| |___ ___) |__) |
 |____/ \___/|___|_____|____/  |____/ \___/ \____\____|_____|____/____/

BANNER

# Build summary
kernel_ver="$(ls -d "${OUT}"/build/linux-* 2>/dev/null | head -n 1 | sed 's/.*linux-//' || echo "unknown")"
buildroot_ver="$(grep -E '^export BR2_VERSION :=' "${BUILDROOT_DIR}/Makefile" 2>/dev/null | sed 's/.*:= *//' || echo "unknown")"
nb_ver="$("${OUT}/target/usr/bin/netbird" version 2>/dev/null || echo "${NETBIRD_TAG}")"

echo "  Build ID:       ${GA_BUILD_TIMESTAMP}"
echo "  Build:          one mode (ADR-0027 D9) — signed by the OTA root chain, all gates"
echo "  Mode:           ${MODE}"
echo "  Defconfig:      ${DEFCONFIG}"
echo "  Buildroot:      ${buildroot_ver}"
echo "  Kernel:         ${kernel_ver}"
echo "  NetBird:        ${nb_ver}"
echo "  HA Core FE:     ${GA_FRONTEND_PYVERSION:-unknown} (${GA_FRONTEND_VERSION:-unknown})"
echo ""

echo "  Output images (this build):"
# Only show images from this build (matching current timestamp)
for f in "${OUT}/images/"*"${GA_BUILD_TIMESTAMP}"*.img.xz "${OUT}/images/"*"${GA_BUILD_TIMESTAMP}"*.raucb; do
  if [[ -f "$f" ]]; then
    sz="$(du -h "$f" | cut -f1)"
    echo "    $(basename "$f")  ${sz}"
    if [[ -f "${f}.sha256" ]]; then
      sha="$(cut -d' ' -f1 "${f}.sha256")"
      echo "      sha256: ${sha}"
    fi
  fi
done
echo ""

echo "  SBOMs:"
[[ -f "${OUT}/images/sbom-cyclonedx.json" ]] && echo "    sbom-cyclonedx.json   (Buildroot packages, CycloneDX 1.6)"
[[ -f "${OUT}/images/sbom-containers.json" ]] && echo "    sbom-containers.json  (Container images + standalone tools)"
echo ""
echo "  Reports:  ${OUT}/images/reports/"
if [[ -f "${OUT}/images/reports/cve-scan-sbom.txt" ]]; then
  cve_count=$(grep -c "CRITICAL\|HIGH" "${OUT}/images/reports/cve-scan-sbom.txt" 2>/dev/null | head -1 | tr -cd '0-9' || echo "0")
  cve_count="${cve_count:-0}"
  echo "    cve-scan-sbom.txt         (${cve_count} CRITICAL/HIGH findings)"
fi
if [[ -f "${OUT}/images/reports/cve-scan-containers.txt" ]]; then
  cve_img_summary=$(tail -1 "${OUT}/images/reports/cve-scan-containers.txt" 2>/dev/null || echo "")
  echo "    cve-scan-containers.txt   (${cve_img_summary})"
fi
[[ -f "${OUT}/images/reports/build-report.html" ]] && echo "    build-report.html         (open in browser)"
echo ""

echo "  Configs:  ${OUT}/images/configs/"
if [[ "${GA_PROVISIONING:-false}" == "true" ]]; then
  echo "  Provisioning image: enabled"
else
  echo "  Provisioning image: skipped (GA_PROVISIONING=true to enable)"
fi
echo "  Legal info: ${OUT}/images/legal-info/"
echo ""
echo "  Build log: ${BUILD_LOG}"
echo ""

# Flash hint — show the command to flash the image to an SD card
img_xz="$(ls "${OUT}/images/"*"${GA_BUILD_TIMESTAMP}"*.img.xz 2>/dev/null | head -n 1 || true)"
if [[ -n "$img_xz" ]]; then
  echo "  To flash this image:"
  echo "    ./scripts/verify-sd.sh --all --vccio5 3v3|1v8 $(basename "$img_xz")   # vccio5: choose per flash, no default (Odoo #1944)"
fi

# Generate HTML build report
_report="${OUT}/images/reports/build-report.html"
_img_name="$(basename "$img_xz" 2>/dev/null || echo "none")"
_img_size="$(du -h "$img_xz" 2>/dev/null | cut -f1 || echo "N/A")"
_img_sha="$(cut -d' ' -f1 "${img_xz}.sha256" 2>/dev/null || echo "N/A")"
_raucb="$(ls "${OUT}/images/"*"${GA_BUILD_TIMESTAMP}"*.raucb 2>/dev/null | head -n 1 || true)"
_raucb_name="$(basename "$_raucb" 2>/dev/null || echo "none")"
_raucb_size="$(du -h "$_raucb" 2>/dev/null | cut -f1 || echo "N/A")"
_cve_sbom_count=$(grep -c "CRITICAL\|HIGH" "${OUT}/images/reports/cve-scan-sbom.txt" 2>/dev/null | head -1 | tr -cd '0-9' || echo "0")
_cve_sbom_count="${_cve_sbom_count:-0}"
_cve_container_summary=$(tail -1 "${OUT}/images/reports/cve-scan-containers.txt" 2>/dev/null || echo "N/A")
_build_tests_pass=$(grep -cE '^\s*PASS' "$BUILD_LOG" 2>/dev/null | head -1 | tr -cd '0-9' || echo "0")
_build_tests_pass="${_build_tests_pass:-0}"
_build_tests_fail=$(grep -cE '^\s*FAIL' "$BUILD_LOG" 2>/dev/null | head -1 | tr -cd '0-9' || echo "0")
_build_tests_fail="${_build_tests_fail:-0}"
_build_tests_skip=$(grep -cE '^\s*SKIP' "$BUILD_LOG" 2>/dev/null | head -1 | tr -cd '0-9' || echo "0")
_build_tests_skip="${_build_tests_skip:-0}"
_source_pins="$(cat "${OUT}/images/configs/source-pins.json" 2>/dev/null || echo "{}")"
_build_duration="$(grep 'Total build time' "$BUILD_LOG" 2>/dev/null | tail -1 || echo "unknown")"

# Disk image sizes (uncompressed)
_data_ext4_size="$(du -h "${OUT}/images/data.ext4" 2>/dev/null | cut -f1 || echo "N/A")"
_rootfs_size="$(du -h "${OUT}/images/rootfs.erofs" 2>/dev/null | cut -f1 || echo "N/A")"
_boot_size="$(du -h "${OUT}/images/boot.vfat" 2>/dev/null | cut -f1 || echo "N/A")"
_disk_img="$(ls "${OUT}/images/haos_"*.img 2>/dev/null | head -n 1 || true)"
_disk_img_size="$(du -h "$_disk_img" 2>/dev/null | cut -f1 || echo "N/A")"

# Container image sizes (tars in hassio build dir)
_container_rows=""
_container_total=0
_images_dir="${OUT}/build/hassio-1.0.0/images"
if [[ -d "$_images_dir" ]]; then
  while IFS= read -r tarfile; do
    _tar_name="$(basename "$tarfile" .tar)"
    # Clean up name: replace _ with / for readability, trim sha256 digest
    _tar_display="$(echo "$_tar_name" | sed 's/@sha256_.*//' | sed 's|_|/|')"
    _tar_bytes="$(stat -c%s "$tarfile" 2>/dev/null || echo 0)"
    _tar_human="$(du -h "$tarfile" 2>/dev/null | cut -f1 || echo "?")"
    _container_total=$(( _container_total + _tar_bytes ))
    _container_rows="${_container_rows}<tr><td class=\"mono\">${_tar_display}</td><td>${_tar_human}</td></tr>"
  done < <(ls -S "$_images_dir"/*.tar 2>/dev/null)
fi
_container_total_human="$(echo "$_container_total" | awk '{printf "%.1f GB", $1/1024/1024/1024}')"

cat > "$_report" <<HTMLEOF
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<title>GA OS Build Report — ${GA_BUILD_TIMESTAMP}</title>
<style>
  body { font-family: -apple-system, BlinkMacSystemFont, 'Segoe UI', Roboto, sans-serif; max-width: 900px; margin: 40px auto; padding: 0 20px; color: #333; background: #fafafa; }
  h1 { color: #2e7d32; border-bottom: 3px solid #2e7d32; padding-bottom: 10px; }
  h2 { color: #1b5e20; margin-top: 30px; }
  table { border-collapse: collapse; width: 100%; margin: 10px 0; }
  th, td { padding: 8px 12px; text-align: left; border: 1px solid #ddd; }
  th { background: #e8f5e9; }
  .pass { color: #2e7d32; font-weight: bold; }
  .fail { color: #c62828; font-weight: bold; }
  .skip { color: #f57f17; }
  .warn { color: #e65100; }
  .mono { font-family: 'Fira Code', 'Consolas', monospace; font-size: 0.9em; }
  .badge { display: inline-block; padding: 4px 12px; border-radius: 4px; color: white; font-weight: bold; font-size: 0.85em; }
  .badge-pass { background: #2e7d32; }
  .badge-fail { background: #c62828; }
  .badge-warn { background: #e65100; }
  .sha { font-size: 0.75em; color: #666; word-break: break-all; }
  pre { background: #f5f5f5; padding: 12px; border-radius: 4px; overflow-x: auto; font-size: 0.85em; }
  .summary-grid { display: grid; grid-template-columns: 1fr 1fr; gap: 15px; }
  .summary-card { background: white; border: 1px solid #ddd; border-radius: 8px; padding: 15px; }
  .footer { margin-top: 40px; padding-top: 15px; border-top: 1px solid #ddd; color: #999; font-size: 0.85em; }
</style>
</head>
<body>
<h1>GA OS Build Report</h1>

<div class="summary-grid">
<div class="summary-card">
  <h3>Build Info</h3>
  <table>
  <tr><td>Build ID</td><td class="mono">${GA_BUILD_TIMESTAMP}</td></tr>
  <tr><td>Date</td><td>${GA_BUILD_DATE:-$(date '+%Y-%m-%d %H:%M:%S')}</td></tr>
  <tr><td>Build</td><td>one mode (ADR-0027 D9)</td></tr>
  <tr><td>Mode</td><td>${MODE}</td></tr>
  <tr><td>Duration</td><td>${_build_duration}</td></tr>
  </table>
</div>
<div class="summary-card">
  <h3>Versions</h3>
  <table>
  <tr><td>Kernel</td><td class="mono">${kernel_ver}</td></tr>
  <tr><td>Buildroot</td><td class="mono">${buildroot_ver}</td></tr>
  <tr><td>NetBird</td><td class="mono">${nb_ver}</td></tr>
  <tr><td>HA Core FE</td><td class="mono">${GA_FRONTEND_PYVERSION:-unknown}</td></tr>
  <tr><td>Defconfig</td><td class="mono">${DEFCONFIG}</td></tr>
  </table>
</div>
</div>

<h2>Output Images</h2>
<table>
<tr><th>File</th><th>Size</th><th>SHA256</th></tr>
<tr><td class="mono">${_img_name}</td><td>${_img_size}</td><td class="sha">${_img_sha}</td></tr>
<tr><td class="mono">${_raucb_name}</td><td>${_raucb_size}</td><td class="sha">$(cut -d' ' -f1 "${_raucb}.sha256" 2>/dev/null || echo "N/A")</td></tr>
</table>

<h2>Disk Layout</h2>
<table>
<tr><th>Partition / Image</th><th>Size</th></tr>
<tr><td>Total disk image (uncompressed)</td><td><strong>${_disk_img_size}</strong></td></tr>
<tr><td>rootfs.erofs</td><td>${_rootfs_size}</td></tr>
<tr><td>boot.vfat</td><td>${_boot_size}</td></tr>
<tr><td>data.ext4</td><td>${_data_ext4_size}</td></tr>
</table>

<h2>Pre-baked Container Images</h2>
<table>
<tr><th>Image</th><th>Size (tar)</th></tr>
${_container_rows}
<tr><td><strong>Total</strong></td><td><strong>${_container_total_human}</strong></td></tr>
</table>

<h2>Build Tests</h2>
<p>
  <span class="badge badge-pass">${_build_tests_pass} PASS</span>
  <span class="badge badge-fail">${_build_tests_fail} FAIL</span>
  <span class="badge badge-warn">${_build_tests_skip} SKIP</span>
</p>
$(if [[ "$_build_tests_fail" -gt 0 ]]; then
  echo "<h3 class='fail'>Failed Tests</h3><pre>"
  grep -E '^\s*FAIL' "$BUILD_LOG" 2>/dev/null
  echo "</pre>"
fi)

<h2>CVE Scan</h2>
<table>
<tr><th>Target</th><th>Findings (CRITICAL/HIGH)</th><th>Status</th></tr>
<tr>
  <td>OS Packages (SBOM)</td>
  <td>${_cve_sbom_count}</td>
  <td>$(if [[ "$_cve_sbom_count" == "0" ]]; then echo '<span class="pass">CLEAN</span>'; elif [[ "$_cve_sbom_count" == "N/A" ]]; then echo '<span class="skip">SKIPPED</span>'; else echo '<span class="fail">FINDINGS</span>'; fi)</td>
</tr>
<tr>
  <td>Container Images (13)</td>
  <td colspan="2">${_cve_container_summary}</td>
</tr>
</table>

<h2>Source Pins</h2>
<pre>$(echo "$_source_pins" | python3 -m json.tool 2>/dev/null || echo "$_source_pins")</pre>

<h2>Artifacts</h2>
<table>
<tr><th>File</th><th>Description</th></tr>
<tr><td class="mono">build.log.xz</td><td>Complete build log (compressed)</td></tr>
<tr><td class="mono">configs/source-pins.json</td><td>Git SHAs of all source repositories</td></tr>
<tr><td class="mono">configs/container-images.lock.json</td><td>Container image digests</td></tr>
$(if [[ -f "${OUT}/images/sbom-cyclonedx.json" ]]; then echo '<tr><td class="mono">sbom-cyclonedx.json</td><td>CycloneDX 1.6 SBOM (OS packages)</td></tr>'; fi)
$(if [[ -f "${OUT}/images/sbom-containers.json" ]]; then echo '<tr><td class="mono">sbom-containers.json</td><td>Container image inventory</td></tr>'; fi)
$(if [[ -f "${OUT}/images/reports/cve-scan-sbom.txt" ]]; then echo '<tr><td class="mono">cve-scan-sbom.txt</td><td>Trivy SBOM scan results</td></tr>'; fi)
$(if [[ -f "${OUT}/images/reports/cve-scan-containers.txt" ]]; then echo '<tr><td class="mono">cve-scan-containers.txt</td><td>Trivy container scan results</td></tr>'; fi)
$(if [[ -d "${OUT}/images/legal-info" ]]; then echo '<tr><td class="mono">legal-info/</td><td>License manifests + source archive</td></tr>'; fi)
</table>

<div class="footer">
  Generated by ga_build.sh | GreenAutarky GmbH | $(date -Iseconds)
</div>
</body>
</html>
HTMLEOF

echo ""
echo "  Build report: ${_report}"
