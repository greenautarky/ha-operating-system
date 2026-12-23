# GA_HAOS external (this tree): the GreenAutarky layer every board builds, the
# third external after upstream HAOS (haos/buildroot-external) and the board.
# Upstream HAOS's own external.mk stays unmodified (haos/); its targets, such
# as linux-check-dotconfig, come from there.
#
# Only GA packages live under package/: package/hassio/ holds GA files that
# the patched upstream hassio package reads (pins, image checks), no .mk.
include $(sort $(wildcard $(BR2_EXTERNAL_GA_HAOS_PATH)/package/*/*.mk))

# Module floors for the vendored golang.org/x/* in the rootfs Go binaries.
# Hooks only (read at recipe time), so it can follow the package includes.
include $(BR2_EXTERNAL_GA_HAOS_PATH)/go-modfloor.mk

# U-Boot with a pinned SOURCE_DATE_EPOCH, so an unchanged bootloader is byte-identical
# between builds and the RAUC hook can skip the write (Odoo #1277, ADR-0047).
include $(BR2_EXTERNAL_GA_HAOS_PATH)/uboot-reproducible.mk

# CPE identifiers for upstream Buildroot packages that ship without one.
#
# Without a CPE, Buildroot's cve-check cannot match a package against NVD at
# all, and the SBOM scan reports it as clean — it is invisible, not safe. This
# file is included AFTER every package/*/*.mk has been evaluated, so the
# <PKG>_CPE_ID_VENDOR route (read once, at eval time) is closed; setting the
# two variables show-info reads (<PKG>_CPE_ID_VALID, <PKG>_CPE_ID) is what
# reaches the SBOM. Only add a CPE verified against NVD: a wrong one looks
# covered and can never match (scan-cves.sh --package-coverage fails on that).
#
# nftables: NVD names it cpe:2.3:a:netfilter:nftables (checked 2026-10-09
# against the NVD mirror the build uses).
NFTABLES_CPE_ID_VALID = YES
NFTABLES_CPE_ID = cpe:2.3:a:netfilter:nftables:$(NFTABLES_VERSION):-:*:*:*:*:*:*

# Fixes carried as patches for packages whose version is pinned by the buildroot
# submodule (an HA tree we do not push to).
#
# The patches live in buildroot-external/patches/<pkg>/ and apply through
# BR2_GLOBAL_PATCH_DIR, after the package's own patches. Buildroot's cve-check
# matches NVD ranges by VERSION and cannot see a backport, so each CVE a patch
# closes is declared here, exactly as the package's own .mk does for the ones
# it patches. <PKG>_IGNORE_CVES is read by show-info (lazily), so appending it
# after the package .mk was evaluated reaches the SBOM; the CVEs then show up
# there as resolved_with_pedigree instead of exploitable.
#
# libglib2 2.82.5: nine patches, 0101-0109, one per CVE. Upstream fixed these in
# 2.84.1 - 2.88.1 and main; a version bump needs a buildroot tree we can push.
#   0101 CVE-2025-13601   0102 CVE-2025-14512   0103 CVE-2026-58010
#   0104 CVE-2026-58011   0105 CVE-2026-58012   0106 CVE-2026-58013
#   0107 CVE-2026-58014   0108 CVE-2026-58015   0109 CVE-2026-58016
LIBGLIB2_IGNORE_CVES += CVE-2025-13601
LIBGLIB2_IGNORE_CVES += CVE-2025-14512
LIBGLIB2_IGNORE_CVES += CVE-2026-58010
LIBGLIB2_IGNORE_CVES += CVE-2026-58011
LIBGLIB2_IGNORE_CVES += CVE-2026-58012
LIBGLIB2_IGNORE_CVES += CVE-2026-58013
LIBGLIB2_IGNORE_CVES += CVE-2026-58014
LIBGLIB2_IGNORE_CVES += CVE-2026-58015
LIBGLIB2_IGNORE_CVES += CVE-2026-58016
# CVE-2025-4056 is in the Windows-only process spawning code (gspawn-win32.c),
# which is not compiled on Linux. Not affected, no patch.
LIBGLIB2_IGNORE_CVES += CVE-2025-4056

# xz: lifted to 5.8.5 by buildroot-external/xz-floor.mk (version floor, no
# patches: the advisories GHSA-5qpq-xqfv-j9pg, GHSA-6cc8-p5mm-29w2, GHSA-x872-m794-cxhv
# (fixed in 5.8.4) and GHSA-vhhh-g38j-pr8q, GHSA-6237-3fq8-r2hg, GHSA-jvh7-x64f-69mg
# (fixed in 5.8.5) have no CVE id to list here).
