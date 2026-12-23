#!/bin/bash
# create-release.sh — Package all release artifacts into a single archive
#
# Run AFTER build + device tests + E2E tests are complete.
# Collects: OS image, RAUC bundle, reports, SBOMs, configs, legal-info,
#           test results, and generates a combined test report.
#
# Usage:
#   ./scripts/create-release.sh [options]
#
#   --build-dir PATH       Build output dir (default: ga_output)
#   --device-output PATH   Device test output (run_all.sh stdout)
#   --e2e-results PATH     Playwright JSON results
#   --device-ip IP         Device IP (for report metadata)
#   --output-dir PATH      Where to write the release archive (default: releases/)
#   --release LABEL        REQUIRED. Full release label, e.g. BOSv1.6.1-rc2.
#                          The release gate (N65, Odoo #2137) refuses unless the
#                          private evidence for LABEL covers THIS image's sha256:
#                          k31-reflash step 11 PASS, onboarding, UI hand test,
#                          sign-off Ahmad + Ramin; iHost >= BOSv1.6.1 also the two
#                          vccio5 fields. See scripts/lib/release-gate.sh.
#   --evidence-dir PATH    Where <LABEL>.gate.txt lives (default
#                          $GA_RELEASE_EVIDENCE_DIR or ~/release-evidence).
#                          Private on purpose: it holds names and dates.
#                          The label's MAJOR.MINOR must equal version.yaml `release_line`
#                          (refused otherwise; --override-gate does NOT bypass this).
#   --board BOARD          ihost (default) or dsgw210. Only images of THAT board
#                          (bos_<BOARD>-*.img.xz) are considered; another board's
#                          newer image in the same directory is never packaged.
#                          dsgw210: LABEL must equal version.yaml gaos_release_dsgw210
#                          (the DSGW's own marker, Odoo #2176 B3). ihost: unchanged.
#   --override-gate REASON Release anyway. REASON (>=15 chars) is written into
#                          the release evidence file. There is no other bypass.
#
# Output:
#   releases/bos_ihost_CoreBox-16.3_prod_YYYYMMDDHHMMSS_release.tar.gz
#
# Contents:
#   images/
#     *.img.xz + *.sha256          OS disk image
#     *.raucb + *.sha256           RAUC OTA bundle
#   reports/
#     build-report.html            Build report (versions, sizes, CVE, tests)
#     test-report.html             Combined test report (build + device + E2E)
#     cve-scan-sbom.txt            CVE scan — OS packages
#     cve-scan-containers.txt      CVE scan — container images
#   configs/
#     source-pins.json             Git SHAs of all source repos
#     container-images.lock.json   Container image digests
#     defconfig                    Buildroot defconfig
#   legal-info/
#     manifest.csv                 License manifest
#     host-manifest.csv            Host tool licenses
#     legal-info-full.tar.xz       Full source archive (GPL compliance)
#   sbom/
#     sbom-cyclonedx.json          CycloneDX 1.6 SBOM (OS packages)
#     sbom-containers.json         Container image inventory

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BUILD_DIR="${BUILD_DIR:-ga_output}"
DEVICE_OUTPUT=""
E2E_RESULTS=""
DEVICE_IP="${DEVICE_IP:-unknown}"
OUTPUT_DIR="${OUTPUT_DIR:-releases}"
RELEASE_LABEL=""
EVIDENCE_DIR="${GA_RELEASE_EVIDENCE_DIR:-$HOME/release-evidence}"
GATE_OVERRIDE=""
BOARD="ihost"

while [[ $# -gt 0 ]]; do
  case $1 in
    --build-dir)      BUILD_DIR="$2"; shift 2 ;;
    --device-output)  DEVICE_OUTPUT="$2"; shift 2 ;;
    --e2e-results)    E2E_RESULTS="$2"; shift 2 ;;
    --device-ip)      DEVICE_IP="$2"; shift 2 ;;
    --output-dir)     OUTPUT_DIR="$2"; shift 2 ;;
    --release)        RELEASE_LABEL="$2"; shift 2 ;;
    --evidence-dir)   EVIDENCE_DIR="$2"; shift 2 ;;
    --override-gate)  GATE_OVERRIDE="$2"; shift 2 ;;
    --board)          BOARD="$2"; shift 2 ;;
    *) echo "Unknown option: $1"; exit 1 ;;
  esac
done

# Find the latest image: highest OS version, then newest build timestamp.
# Not `ls | sort | tail -1`: that is a lexical sort, which puts
# bos_ihost-16.3.1.9_… AFTER bos_ihost-16.3.1.10_… (and a …_provisioning image
# after the disk image of the same build), so the release would package an
# older build whenever both sit in images/ — and ga-builder keeps several.
# shellcheck source=lib/os-version.sh
. "${SCRIPT_DIR}/lib/os-version.sh"
# shellcheck source=lib/sha-sidecar.sh
. "${SCRIPT_DIR}/lib/sha-sidecar.sh"
# The board picks the image (Odoo #2176 B3): ga-builder keeps the images of BOTH
# boards in one directory, and "newest of any board" could package a DSGW image
# under an iHost label (or the reverse). Unknown board: refuse, never guess.
case "$BOARD" in
  ihost|dsgw210) ;;
  *) echo "ERROR: --board must be ihost or dsgw210, got '${BOARD}'" >&2; exit 1 ;;
esac
IMG_XZ="$(newest_bos_image "${BUILD_DIR}/images/bos_${BOARD}-"*.img.xz || true)"
if [[ -z "$IMG_XZ" ]]; then
  echo "ERROR: No bos_${BOARD}-*.img.xz found in ${BUILD_DIR}/images/ (--board ${BOARD}; images of another board are never used)" >&2
  exit 1
fi

# --- Release gate (N65, Odoo #2137): no release without complete evidence for
# THIS image's sha256. Fail closed, before anything is staged. The expected
# hash is computed from the file being released, never read from the evidence.
# shellcheck source=lib/release-gate.sh
. "${SCRIPT_DIR}/lib/release-gate.sh"
if ! [[ "$RELEASE_LABEL" =~ ^BOSv[0-9]+\.[0-9]+\.[0-9]+(-rc[0-9]+)?$ ]]; then
  echo "ERROR: --release LABEL is required and must be the full label (e.g. BOSv1.6.1-rc2), got '${RELEASE_LABEL}'" >&2
  exit 1
fi
# Release line guard BEFORE the gate and outside --override-gate: a label of another
# line must never reach (or bypass) this branch's evidence rules. See release-gate.sh.
if ! LINE_OUT="$(ga_release_line_check "$RELEASE_LABEL")"; then
  echo "ERROR: ${RELEASE_LABEL} does not belong to this branch's release line - refusing (no override):" >&2
  printf '%s\n' "$LINE_OUT" >&2
  exit 1
fi
# A DSGW release carries the DSGW's own marker (ADR-0055 amendment, 1.6.3): the label
# must be the one version.yaml bakes into that board, so an iHost label cannot package
# a DSGW image. Read from the tree this script belongs to; no override.
VERSION_YAML="${GA_VERSION_YAML:-${SCRIPT_DIR}/../version.yaml}"
if [[ "$BOARD" == dsgw210 ]]; then
  _marker="$(sed -nE 's/^gaos_release_dsgw210:[[:space:]]*([^#[:space:]]+).*/\1/p' "$VERSION_YAML" | head -n 1)"
  if [[ -z "$_marker" ]]; then
    echo "ERROR: version.yaml has no gaos_release_dsgw210 marker - refusing a dsgw210 release" >&2; exit 1
  fi
  if [[ "$_marker" != "$RELEASE_LABEL" ]]; then
    echo "ERROR: --release ${RELEASE_LABEL} is not the dsgw210 marker in version.yaml (${_marker}) - refusing (no override)" >&2; exit 1
  fi
fi
GATE_EVIDENCE="${EVIDENCE_DIR}/${RELEASE_LABEL}.gate.txt"
echo "Release gate: ${RELEASE_LABEL} / $(basename "$IMG_XZ") <- ${GATE_EVIDENCE}"
if GATE_OUT="$(ga_release_gate_check "$GATE_EVIDENCE" "$RELEASE_LABEL" "$IMG_XZ" "$BOARD")"; then
  echo "  gate evidence complete for the exact image sha256"
else
  echo "ERROR: release gate REFUSES ${RELEASE_LABEL} (N65) - missing or invalid:" >&2
  printf '%s\n' "$GATE_OUT" >&2
  if [[ -n "$GATE_OVERRIDE" ]]; then
    ga_release_gate_override "$GATE_EVIDENCE" "$RELEASE_LABEL" "$IMG_XZ" "$GATE_OVERRIDE" \
      || { echo "ERROR: override refused" >&2; exit 1; }
    echo "WARNING: RELEASE GATE OVERRIDDEN - reason recorded in ${GATE_EVIDENCE}: ${GATE_OVERRIDE}" >&2
  else
    echo "Record the missing parts (k31-reflash.sh; release-evidence sign ${RELEASE_LABEL} ...) - or --override-gate \"<written reason>\"." >&2
    exit 1
  fi
fi

# Extract build ID from filename (bos_ihost_CoreBox-16.3_prod_20260331112238.img.xz)
IMG_BASE="$(basename "$IMG_XZ" .img.xz)"
BUILD_ID="$(echo "$IMG_BASE" | grep -oP '\d{14}$' || echo "unknown")"
echo "Release for: $IMG_BASE (build $BUILD_ID)"

# Create temp staging dir
STAGE_DIR="$(mktemp -d)"
trap 'rm -rf "$STAGE_DIR"' EXIT

mkdir -p "$STAGE_DIR/images" "$STAGE_DIR/reports" "$STAGE_DIR/configs" \
         "$STAGE_DIR/legal-info" "$STAGE_DIR/sbom"

# --- 1. Images ---
echo "[1/6] Collecting images..."
for ext in img.xz img.xz.sha256 raucb raucb.sha256; do
  f="${BUILD_DIR}/images/${IMG_BASE}.${ext}"
  [[ -f "$f" ]] && cp "$f" "$STAGE_DIR/images/"
done

# --- 2. Reports ---
echo "[2/6] Collecting reports..."
for f in build-report.html cve-scan-sbom.txt cve-scan-containers.txt; do
  [[ -f "${BUILD_DIR}/images/reports/$f" ]] && cp "${BUILD_DIR}/images/reports/$f" "$STAGE_DIR/reports/"
done

# Generate combined test report if test results are available
if [[ -n "$DEVICE_OUTPUT" ]] || [[ -n "$E2E_RESULTS" ]]; then
  echo "  Generating combined test report..."
  REPORT_ARGS=(
    --build-report "${BUILD_DIR}/images/reports/build-report.html"
    --output "$STAGE_DIR/reports/test-report.html"
    --build-id "$BUILD_ID"
    --device-ip "$DEVICE_IP"
  )
  [[ -n "$DEVICE_OUTPUT" ]] && REPORT_ARGS+=(--device-output "$DEVICE_OUTPUT")
  [[ -n "$E2E_RESULTS" ]] && REPORT_ARGS+=(--e2e-results "$E2E_RESULTS")
  "${SCRIPT_DIR}/../tests/generate-report.sh" "${REPORT_ARGS[@]}" || echo "  WARN: test report generation failed"
fi

# Generate changelog
echo "  Generating changelog..."
"${SCRIPT_DIR}/generate-changelog.sh" \
  --build-dir "$BUILD_DIR" \
  --output "$STAGE_DIR/CHANGELOG.md" 2>/dev/null || echo "  WARN: changelog generation failed"

# Copy Playwright HTML report if available
PW_REPORT="$(dirname "$SCRIPT_DIR")/tests/e2e/playwright-report"
if [[ -d "$PW_REPORT" ]]; then
  cp -r "$PW_REPORT" "$STAGE_DIR/reports/playwright-report"
fi

# --- 3. Configs ---
echo "[3/6] Collecting configs..."
for f in source-pins.json container-images.lock.json container-images.lock; do
  [[ -f "${BUILD_DIR}/images/configs/$f" ]] && cp "${BUILD_DIR}/images/configs/$f" "$STAGE_DIR/configs/"
done
# Copy defconfig
DEFCONFIG="${BUILD_DIR}/.config"
[[ -f "$DEFCONFIG" ]] && cp "$DEFCONFIG" "$STAGE_DIR/configs/defconfig"

# --- 4. Legal info ---
echo "[4/6] Collecting legal-info..."
for f in manifest.csv host-manifest.csv; do
  [[ -f "${BUILD_DIR}/images/legal-info/$f" ]] && cp "${BUILD_DIR}/images/legal-info/$f" "$STAGE_DIR/legal-info/"
done
# Include full source archive if present (large — ~500MB+)
LEGAL_TAR="${BUILD_DIR}/images/legal-info/legal-info-full.tar.xz"
if [[ -f "$LEGAL_TAR" ]]; then
  cp "$LEGAL_TAR" "$STAGE_DIR/legal-info/"
fi

# --- 5. SBOMs ---
echo "[5/6] Collecting SBOMs..."
# The CycloneDX SBOM is CRA release evidence — a prod release must not be staged
# without it. Fail closed on a prod build (detected from the _prod_ filename);
# warn on non-prod. (#772)
_sbom_cdx="${BUILD_DIR}/images/sbom-cyclonedx.json"
if [[ -f "$_sbom_cdx" ]]; then
  cp "$_sbom_cdx" "$STAGE_DIR/sbom/"
elif [[ "$IMG_BASE" == *_prod_* ]]; then
  echo "ERROR: prod release has no CycloneDX SBOM ($_sbom_cdx) — refusing to stage a release without it (#772)" >&2
  exit 1
else
  echo "WARN: no CycloneDX SBOM ($_sbom_cdx) — non-prod release, continuing" >&2
fi
[[ -f "${BUILD_DIR}/images/sbom-containers.json" ]] && cp "${BUILD_DIR}/images/sbom-containers.json" "$STAGE_DIR/sbom/"

# --- 6. Create archive ---
echo "[6/6] Creating release archive..."
mkdir -p "$OUTPUT_DIR"
RELEASE_FILE="${OUTPUT_DIR}/${IMG_BASE}_release.tar.gz"
tar -czf "$RELEASE_FILE" -C "$STAGE_DIR" .

RELEASE_SIZE="$(du -h "$RELEASE_FILE" | cut -f1)"
echo ""
echo "=================================================="
echo "  Release archive: $RELEASE_FILE"
echo "  Size: $RELEASE_SIZE"
echo "=================================================="
echo ""
echo "  Contents:"
tar -tzf "$RELEASE_FILE" | sed 's|^./||' | grep -v '/$' | sort | sed 's/^/    /'
echo ""

# Generate SHA256 for the release archive
ga_write_sha_sidecar "$RELEASE_FILE" || exit 1   # "<sha256>  <basename>" (Odoo #1663)
echo "  SHA256: $(cat "${RELEASE_FILE}.sha256")"
