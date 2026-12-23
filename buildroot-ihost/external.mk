include $(sort $(wildcard $(BR2_EXTERNAL_IHOST_PATH)/package/*/*.mk))
# Add-on images pre-baked into the data partition (GA patch 0131 reads this;
# upstream HAOS's hassio.mk defines it empty, so "=" and not "?="). The pin
# file lives in the GA layer, where the pin gates read it too
# (scripts/lib/tree-paths.sh GA_ADDON_PINS_ihost). A make command-line value
# still wins.
HASSIO_ADDON_IMAGES_JSON = $(BR2_EXTERNAL_GA_HAOS_PATH)/package/hassio/addon-images.json

# --- U-Boot build time, pinned to the bootloader already installed (Odoo #1277, ADR-0047) ----------------
# The iHost bootloader of the released bundles (u-boot-rockchip.bin sha256 6ccba8df7c29b5bd..., spl.img sha256
# ad3e1c621590aae9...) was built on 2026-11-12 19:31:23 UTC (banner) with the FIT image stamped by mkimage 4 s
# later (19:31:27). These two values reproduce those bytes exactly, so a device that carries that bootloader
# gets no bootloader write at all from the OTA. Read before buildroot-external/uboot-reproducible.mk, which
# gives every other board its own constant. Changing either value rewrites the bootloader on every device
# once; the sha256 constant (uboot-rockchip.sha256 next to the board meta) follows in the same commit.
GA_UBOOT_SOURCE_DATE_EPOCH = 1794511883
GA_UBOOT_FIT_EPOCH = 1794511887
