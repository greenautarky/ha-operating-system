include $(sort $(wildcard $(BR2_EXTERNAL_DSGW210_PATH)/package/*/*.mk))

# --- Data-partition bake (GA layer, patches 0131/0133) ----------------------
# BOSv1.6 dev bake: this board bakes EVERY image (Supervisor, plugins, Core,
# add-ons), all aarch64, from haos-version line/1.6/dev.json. Core 2026.10 needs
# Supervisor 2026.10 (#1186): never pair it with 2025.11.
GA_HASSIO_SKIP_IMAGES =
# Board pins (patch 0133): what the bake compares the channel with, instead of
# the iHost pins in version.yaml. They MUST equal dev.json (supervisor, core).
# Supervisor 2026.10.5.6 = 2026.10.5.5 with orjson replaced by meteorjson (Odoo #2286); 2026.10.5.5 = 2026.10.5.4 + Alpine libzstd 1.6.0-r1 (CVE-2026-124851), the iHost pin; 5.4 = 5.3 + the F3 pull stall timeout (300 s); aarch64 image tag == io.hass.version label.
GA_HASSIO_SUPERVISOR_PIN = 2026.10.5.6
# Core = the GA aarch64 release build 2026.10.4.8 (sha256:634b1197..., orjson replaced by meteorjson, Odoo #2286; before: 2026.10.4.7 sha256:a3b333ef..., Debian refresh 2026-12-07 ffmpeg/linux-libc-dev; before: 2026.10.4.6 sha256:8b2bb4d2..., mariadb CVE rebuild 2026-11-23; before: 2026.10.4.5 sha256:e4e2cd81..., io.hass.version
# 2026.10.4.5, arch aarch64; = 2026.10.4.4 rebuilt on the 2026-11-18 Debian refresh,
# CVE-2026-99306). NOT a -dev tag: the Supervisor rates 2026.10.4.3-dev
# AwesomeVersion UNKNOWN, so it ignores the baked image (Odoo #1985).
GA_HASSIO_CORE_PIN = 2026.10.4.8
# The iHost's add-on set minus ga_ihosthardwarecontrol (armv7-only), see the file.
HASSIO_ADDON_IMAGES_JSON = $(BR2_EXTERNAL_DSGW210_PATH)/addon-images.json

# --- legal-info: Linux 6.18.71 license hashes (CE/delivery, Thomas 2026-12-01) ---
# Buildroot checks EVERY hash file in $(PKG)_HASH_FILES, and that list always contains the
# package's own linux/linux.hash. The pinned Buildroot's file carries the GPL-2.0 hash of an
# older kernel family, so `legal-info` failed for 6.18.54 ("LICENSES/preferred/GPL-2.0 has wrong
# sha256 hash") even with the board's correct file in BR2_GLOBAL_PATCH_DIR beside it. Here the
# list is the board's file only, for this board only (this external.mk is read after linux.mk and
# only in a DSGW-210 build). The check itself stays on: tarball and license texts are verified
# against the board's file. A kernel bump without a new hash file does NOT fail in Buildroot
# itself (BR2_DOWNLOAD_FORCE_CHECK_HASHES is off: the tarball is then used unchecked, measured
# 2026-12-23); scripts/dsgw210/check-haos-patch-mirror.sh fails the configure instead.
LINUX_HASH_FILES = $(BR2_EXTERNAL_DSGW210_PATH)/board/dusun/dsgw210/patches/linux/linux.hash
LINUX_HEADERS_HASH_FILES = $(BR2_EXTERNAL_DSGW210_PATH)/board/dusun/dsgw210/patches/linux-headers/6.18.71/linux-headers.hash
