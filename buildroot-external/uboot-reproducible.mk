# U-Boot is built reproducibly: its own SOURCE_DATE_EPOCH, a constant (Odoo #1277, ADR-0047).
#
# Why: the RAUC hook (haos patch 0114) writes the one and only bootloader on a device only
# when spl.img differs from the disk. Without a pinned epoch every clean U-Boot build differs
# from the last one in 24 bytes (iHost) / 56 bytes (DSGW-210): the "U-Boot ... (Mon DD YYYY -
# HH:MM:SS +0000)" banner (twice or three times), the FIT image timestamp in u-boot.itb at
# 0x80004c, and on the DSGW-210 the FIT hash over the U-Boot that carries the banner (0x8001a4).
# Measured on released bundles (docs/RAUC-SLOTS.md, "The bootloader slot").
#
# What it is NOT: not the commit date of a release (that would differ in every release and
# defeat the purpose), not derived from the inputs. The value never has to change: every real
# input change (U-Boot version, patch, config fragment, rkbin / ATF blob, toolchain) changes
# the bytes by itself, and the hook compares BYTES, so no change can hide behind a constant.
# Changing the value rewrites the bootloader on every device once; do not touch it per release.
#
# Scope: UBOOT_MAKE_OPTS and ARM_TRUSTED_FIRMWARE_MAKE_OPTS only, so U-Boot's own `make` (version banner, mkimage, binman) sees
# SOURCE_DATE_EPOCH. Nothing else in the image gets a new timestamp: Buildroot's global
# BR2_REPRODUCIBLE / SOURCE_DATE_EPOCH stays unset (boot.scr, rootfs, kernel are untouched).
# 1797984000 = 2026-12-23 00:00:00 UTC, the date of the decision.
GA_UBOOT_SOURCE_DATE_EPOCH = 1797984000
UBOOT_MAKE_OPTS += SOURCE_DATE_EPOCH=$(GA_UBOOT_SOURCE_DATE_EPOCH)

# TF-A (BL31, built for the DSGW-210 and linked into u-boot.itb) prints "Built : HH:MM:SS, Mon DD YYYY"
# from __TIME__/__DATE__ unless BUILD_MESSAGE_TIMESTAMP is given, and that string (plus the FIT hash over BL31)
# sits in the bootloader: the released DSGW-210 bytes carry the date ATF was last REBUILT, not U-Boot's. Same
# epoch, same format as __TIME__ ", " __DATE__ (day padded with a space): a function of the pin, not of the clock.
GA_ATF_BUILD_TIMESTAMP = $(shell LC_ALL=C date -u -d @$(GA_UBOOT_SOURCE_DATE_EPOCH) '+%H:%M:%S, %b %e %Y')
ARM_TRUSTED_FIRMWARE_MAKE_OPTS += BUILD_MESSAGE_TIMESTAMP='"$(GA_ATF_BUILD_TIMESTAMP)"'
