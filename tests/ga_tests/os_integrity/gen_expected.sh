#!/usr/bin/env bash
# gen_expected.sh — bake the DECLARED state into expected.env, repo-side.
#
# WHY THIS FILE EXISTS
# ====================
# On 2026-08-20 the flashed rc3 image carried OpenSSL 3.4.4 while master
# declared 3.5.7 (#369, merged the day before): the bake moved the buildroot
# submodule POINTER but never updated the submodule, and the only thing that
# said so was a human running `openssl version` on the device. The same day,
# four add-on pipelines were found building from a base their build.yaml did
# not declare. One class: DECLARATION AND ARTEFACT, COMPARED BY NOBODY.
#
# The os_integrity suite is that comparison, on the device. This generator is
# its declaration side: every expectation here is read from the repo's pinned
# declarations — version.yaml, the defconfig, the buildroot submodule pointer,
# addon-images.json — and NEVER from the artefact under test (N2: an audit
# must not derive its expected value from the thing it audits).
#
# Run this on the LAPTOP/CI before shipping tests to a device. It fails closed:
# an expectation it cannot derive is an error, never a blank — a blank would
# make the device test skip, and "could not check" must never read as green.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
# ABSOLUTE, and derived from REPO_ROOT rather than from the caller's cwd.
#
# It used to be `$(dirname "$0")/expected.env` — relative to wherever the
# caller happened to stand — and the very next line cd's to REPO_ROOT, pulling
# the ground out from under it. So the generator worked only when invoked from
# the repo root, and failed everywhere else with:
#
#   _os/tests/ga_tests/os_integrity/gen_expected.sh: line NNN:
#   _os/tests/ga_tests/os_integrity/expected.env: No such file or directory
#
# Which is how ga-ops' release-train checks the OS tree out — into `_os/`, and
# runs from the workspace above it. The train's testgate therefore failed on
# EVERY run since the step was added, and the real-boot device suites behind it
# have never executed once. A red gate that is red for a path bug is worse than
# no gate: it trains everyone to read past the colour, which is exactly what
# happened across rc41, rc42 and rc43.
OUT="$REPO_ROOT/tests/ga_tests/os_integrity/expected.env"
cd "$REPO_ROOT"
[ -d "$(dirname "$OUT")" ] || { echo "gen_expected: ERROR: $(dirname "$OUT") does not exist — is $REPO_ROOT really the repo root?" >&2; exit 1; }

fail() { echo "gen_expected: ERROR: $*" >&2; exit 1; }

# --- gaos_release + core, from version.yaml -------------------------------
REL=$(awk '/^gaos_release:/{print $2; exit}' version.yaml)
[ -n "$REL" ] || fail "no gaos_release in version.yaml"
CORE=$(awk -F'"' '/^  homeassistant_core:/{print $2; exit}' version.yaml)
[ -n "$CORE" ] || fail "no homeassistant_core pin in version.yaml"
SUPERVISOR=$(awk -F'"' '/^  homeassistant_supervisor:/{print $2; exit}' version.yaml)
[ -n "$SUPERVISOR" ] || fail "no homeassistant_supervisor pin in version.yaml"

# --- kernel, from the live defconfig --------------------------------------
KERNEL=$(sed -nE 's/^BR2_LINUX_KERNEL_CUSTOM_VERSION_VALUE="([0-9.]+)"/\1/p' buildroot-ihost/configs/ga_ihost_full_defconfig | head -1)
[ -n "$KERNEL" ] || fail "no kernel version in ga_ihost_full_defconfig"
KERNEL_DSGW210=$(sed -nE 's/^BR2_LINUX_KERNEL_CUSTOM_VERSION_VALUE="([0-9.]+)"/\1/p' buildroot-dsgw210/configs/dsgw210_defconfig | head -1)
[ -n "$KERNEL_DSGW210" ] || fail "no kernel version in dsgw210_defconfig"

# --- openssl, from the PINNED buildroot --------------------------------------
# Buildroot is the submodule upstream HAOS pins (haos/buildroot); the pointer is
# read from the haos/ commit THIS tree pins. Two sources, in order of preference:
#   1. an initialised haos/buildroot checkout — but ONLY if it sits exactly on
#      that commit (reading a drifted checkout would repeat the rc3 defect);
#   2. the pinned commit fetched straight from GitHub.
# No third fallback. If neither works, this fails.
HAOS_SHA=$(git ls-tree HEAD haos | awk '{print $3}')
[ -n "$HAOS_SHA" ] || fail "no haos submodule pointer on HEAD"
BR_SHA=$(git -C haos ls-tree "$HAOS_SHA" buildroot 2>/dev/null | awk '{print $3}')
[ -n "$BR_SHA" ] || fail "cannot read the buildroot pointer of haos @ ${HAOS_SHA} (git submodule update --init --depth 1 haos)"
OPENSSL=""
if [ -f haos/buildroot/package/libopenssl/libopenssl.mk ] \
   && [ "$(git -C haos/buildroot rev-parse HEAD 2>/dev/null)" = "$BR_SHA" ]; then
  OPENSSL=$(grep -E '^LIBOPENSSL_VERSION = ' haos/buildroot/package/libopenssl/libopenssl.mk | awk '{print $3}')
else
  OPENSSL=$(curl -fsS "https://raw.githubusercontent.com/home-assistant/buildroot/${BR_SHA}/package/libopenssl/libopenssl.mk" \
              | grep -E '^LIBOPENSSL_VERSION = ' | awk '{print $3}') || true
fi
[ -n "$OPENSSL" ] || fail "could not derive OpenSSL from buildroot @ ${BR_SHA} (checkout drifted or unreachable) — refusing to emit a blank expectation"

# --- add-on images, from the bake pin file --------------------------------
ADDONS=$(python3 - <<'PY'
import json
d = json.load(open("buildroot-external/package/hassio/addon-images.json"))["addons"]
out = []
for slug, e in sorted(d.items()):
    out.append(f"{slug}={e['image'].replace('{arch}','armv7')}:{e['version']}")
print(" ".join(out))
PY
)
[ -n "$ADDONS" ] || fail "no addons in addon-images.json"
N_ADDONS=$(echo "$ADDONS" | wc -w)
[ "$N_ADDONS" -ge 6 ] || fail "only ${N_ADDONS} addons derived — coverage too low to be plausible"

# --- the version plane the SUPERVISOR reads -------------------------------
# Plugins and Core are NOT pinned in this repo — the Supervisor resolves them
# from greenautarky/haos-version {channel}.json (ADR-0018 §2). This is the one
# expectation group whose source is that JSON. Fetched REPO-SIDE for the channel
# the caller names — never read from the device, which is the artefact under test.
#   CHANNEL=beta sh gen_expected.sh   → expectations for a beta canary
# The channel is DECLARED in the defconfig the image is built from — read it
# there, so OSI-19 compares declaration against device instead of comparing
# the device against whatever the operator happened to type. An explicit
# CHANNEL= still wins, for probing a device built from another tree.
if [ -z "${CHANNEL:-}" ]; then
  if grep -q "^BR2_PACKAGE_HASSIO_CHANNEL_BETA=y" buildroot-ihost/configs/ga_ihost_full_defconfig 2>/dev/null; then
    CHANNEL=beta
  elif grep -q "^BR2_PACKAGE_HASSIO_CHANNEL_DEV=y" buildroot-ihost/configs/ga_ihost_full_defconfig 2>/dev/null; then
    CHANNEL=dev
  else
    CHANNEL=stable
  fi
fi
# The branch is the one the BUILD reads — hassio.mk's HASSIO_VERSION_URL, the
# live line, never a copy here. It was a hardcoded .../main/ until the rc5
# dress rehearsal baked from candidate/stable-1.4: a copy would have described
# main's stable.json (upstream plugins) while the image carries the candidate's.
# hassio.mk is upstream HAOS's with GA patch 0131 applied; --cat shows it as
# the build sees it, without touching the haos/ working tree.
VERSION_URL=$(scripts/apply-haos-patches.sh --cat buildroot-external/package/hassio/hassio.mk \
  | sed -nE 's/^HASSIO_VERSION_URL[[:space:]]*\??=[[:space:]]*"([^"]+)"[[:space:]]*$/\1/p' | head -1)
[ -n "$VERSION_URL" ] || fail "no HASSIO_VERSION_URL in the patched haos hassio.mk (scripts/apply-haos-patches.sh --cat) — refusing to guess a branch"
# Which file the BAKE reads for this release label (an -rcN bakes line/1.6/rc.json, Odoo #1610): the
# one rule, buildroot-external/package/hassio/bake-source-file.sh. EXPECTED_CHANNEL below stays the
# DEVICE channel (updater.json says stable); only the component versions come from the bake file.
BAKE_SRC=$(buildroot-external/package/hassio/bake-source-file.sh "$REL" "$CHANNEL") \
  || fail "bake-source-file.sh failed for release '$REL' channel '$CHANNEL'"
PLUGINS=$(CHANNEL="$BAKE_SRC" VERSION_URL="$VERSION_URL" python3 - <<'PYEOF'
import json, os, sys, urllib.request
url = os.environ["VERSION_URL"] + os.environ["CHANNEL"] + ".json"
try:
    d = json.loads(urllib.request.urlopen(url, timeout=20).read())
except Exception as e:
    sys.exit("could not fetch " + url + ": " + str(e))
imgs = d.get("images", {})
out = []
for slug in ("dns", "cli", "audio", "observer", "multicast"):
    v, tmpl = d.get(slug), imgs.get(slug)
    if not v or not tmpl:
        sys.exit("channel json missing version or image template for " + slug)
    out.append(slug + "=" + tmpl.replace("{arch}", "armv7") + ":" + v)
print(" ".join(out))
PYEOF
) || fail "could not derive plugin expectations for channel $CHANNEL"
N_PLUGINS=$(echo "$PLUGINS" | wc -w)
[ "$N_PLUGINS" -eq 5 ] || fail "expected 5 plugins from the channel json, got ${N_PLUGINS}"

cat > "$OUT" <<EOF
# GENERATED by gen_expected.sh from the repo's declarations — do not edit.
# source commit: $(git rev-parse --short HEAD)  generated: pinned values only, no timestamps
EXPECTED_GA_RELEASE="$REL"
EXPECTED_KERNEL="$KERNEL"
EXPECTED_KERNEL_DSGW210="$KERNEL_DSGW210"
EXPECTED_OPENSSL="$OPENSSL"
EXPECTED_CORE="$CORE"
EXPECTED_SUPERVISOR="$SUPERVISOR"
EXPECTED_ADDON_IMAGES="$ADDONS"
EXPECTED_CHANNEL="$CHANNEL"
EXPECTED_PLUGINS="$PLUGINS"
EOF
echo "expected.env written:"
sed 's/^/  /' "$OUT"
