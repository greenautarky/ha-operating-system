# RAUC slots — what a fresh image puts in them, and how a rollback target is proven

Scope: the Sonoff iHost image (`buildroot-ihost`), RAUC 1.13 as pinned by
buildroot, U-Boot bootloader backend. Facts below are read from the build
sources and the pinned RAUC source, not recalled; each section names its file.

## Layout

GPT, 1 MiB aligned (`buildroot-external/genimage/partitions-os-gpt.cfg`,
`hdimage-gpt.cfg`; the `hybrid` layout is a symlink to the gpt one):

| partition          | size  | RAUC slot        | bootname | content in a fresh image      |
|--------------------|-------|------------------|----------|-------------------------------|
| (spl, no entry)    | 16M   | `spl.0`          |          | `u-boot-rockchip.bin`         |
| `hassos-boot`      | 16M   | `boot.0`         |          | `boot.vfat` (boot.scr, dtbs)  |
| `hassos-kernel0`   | 24M   | `kernel.0`       | A        | `kernel.img`                  |
| `hassos-system0`   | 300M  | `rootfs.0`       | (A)      | rootfs image (erofs)          |
| `hassos-kernel1`   | 24M   | `kernel.1`       | B        | `kernel.img` — **same bytes** |
| `hassos-system1`   | 300M  | `rootfs.1`       | (B)      | rootfs image — **same bytes** |
| `hassos-bootstate` | 8M    |                  |          | U-Boot env (empty at flash)   |
| `hassos-overlay`   | 96M   |                  |          | `overlay.ext4`                |
| `hassos-data`      | rest  |                  |          | data image                    |

Slot pairs: `rootfs.N` has `parent=kernel.N`, and the bootname lives on the
kernel slot (`buildroot-external/ota/system.conf.gtpl`).

**Both slot pairs are populated since 2026-08-19 (#349).** The partitions were
always allocated; before that only slot 0 had an `image =`, so a fresh SD flash
left `hassos-kernel1`/`hassos-system1` as zeros. A flashed device now boots slot
A and carries a byte-identical copy of the same OS in slot B. The `.img` and the
flash time are unchanged (the partitions were already sized); only the `.img.xz`
grew, by roughly the compressed size of kernel + rootfs.

**The first OTA overwrites slot B**, exactly as before: RAUC installs into the
inactive slot, marks it active in U-Boot (`BOOT_ORDER`, `BOOT_B_LEFT`) and the
device boots B; the next OTA goes into A.

## What `rauc status` says about a fresh device, and why

`statusfile=/mnt/boot/rauc.db` — one central GKeyFile on the boot partition
(`system.conf.gtpl`). RAUC only writes it on `rauc install` (`status=pending`
before the slot is written, `failed` or `ok` after, plus `installed.timestamp`
and `bundle.version`). A flash writes no `rauc.db` at all; on first boot
`raucdb-update` seeds `bundle.version` from `/etc/os-release` for `boot.0` and
the **booted** slot only, without a timestamp.

So on a fresh device `rauc status --detailed` reports the inactive slot with no
bundle version and no install record even though the bytes are there. That is
RAUC's install ledger being accurate: nothing was installed. It is **not**
pre-populated by the image, deliberately:

* `rauc.db` lives in the boot partition, and the OTA hook (`ota/rauc-hook`,
  `install_boot`) copies the bundle's `boot.vfat` over `/mnt/boot` wholesale.
  Image and bundle share one `boot.vfat`, so a baked-in `rauc.db` would
  overwrite the device's real install history on every OTA.
* `installed.timestamp` means "RAUC wrote and verified this slot on this
  device". The rollback gate below rests on that meaning.
* A record baked at build time attests the image, not the card. A flash that
  stopped half-way through slot B would still carry it.

`boot_status` for slot B is `good` on a fresh device: U-Boot defaults
`BOOT_B_LEFT=3` when the bootstate partition is empty
(`buildroot-ihost/board/sonoff/ihost/uboot-boot.ush`). It is the bootloader's
try counter and says nothing about content — which is why it is not the gate.

`--output-format=json` is not available: `BR2_PACKAGE_RAUC_JSON` is unset in
the iHost defconfigs and RAUC aborts on the option. The shell formatter
(`KEY='value'`) is the machine-readable interface; it is parsed, never
`eval`'d.

## How "is there something to roll back to" is answered

`/usr/libexec/ga-rauc-slots` (timer: 90 s after boot, then every 10 min)
publishes the slot picture to the ga_manager add-on's private data dir. Its
`rollback.possible` is true only when the inactive slot has `boot_status=good`
**and** at least one observed evidence holds:

1. **`ever_installed`** — `installed.timestamp` in the slot group (RAUC wrote
   and verified it on this device).
2. **`booted_ok`** — this slot booted this device and stayed up past 600 s
   (`/mnt/data/ga-slot-boots.json`, written by the collector itself).
3. **`mirror_of_booted`** (since 2026-09-13) — the inactive slot group is
   **byte-identical to the booted one**, measured on the device with `cmp`
   over the partitions (2 x 24M + 2 x 300M, nice 19, idle IO class where the
   scheduler honours it, bounded, and not before 600 s of uptime so the first
   tick after boot stays cheap).
   Cached in `/mnt/data/ga-slot-mirror.json` keyed on the target and the slot
   it was compared with, so the read happens once per device lifetime; a
   reflash wipes `/mnt/data` and the record with it. Consulted only while RAUC
   has never touched the target (no `status`, no timestamp): the moment an
   install starts, finished or not, the identity evidence is discarded. A
   comparison that does not finish leaves **no** verdict (retried next tick).

A fresh flash therefore reports `rollback.possible=true` for slot B with
`installed_version=null`, `ever_installed=false`, `mirror_of_booted=true` — no
version is compared and none is invented. An older image whose slot B is zeros
reports `false` with a reason that says the content differs. The booted slot is
always bootable by demonstration.

## The release floor: which bundles a device will install

Every install goes through the RAUC system `pre-install` handler
`/usr/lib/rauc/ga-release-floor`, declared in `/etc/rauc/system.conf` and so
taken from the **running** rootfs, never from the bundle. It compares the
bundle's `[meta.ga] release=` with `/etc/ga-release`:

| bundle | verdict |
|---|---|
| same release (reinstall) or newer | installed |
| older release | refused, nothing written, no reboot |
| no `[meta.ga] release=` (built before the floor) | refused |
| malformed release, or the device's own release unreadable | refused |

Order: `BOSvX.Y.Z-devN < BOSvX.Y.Z-rcN < BOSvX.Y.Z`, numeric per field, so
`BOSv1.3.0-rc56 < BOSv1.4.0-rc1 < BOSv1.4.0-rc2 < BOSv1.4.0 < BOSv1.4.1-rc1`.
A refusal shows up as `Pre-install handler error` from `rauc install`, as exit
5 from `ga-rauc-install`, and in the journal as `[ga-release-floor] REFUSED: …`.

### Going back to an older release

The fleet path (fleet-manager → ga_manager → `ga-rauc-install`) cannot install
an older bundle on a device that runs the floor, by design. What still works:

1. **Roll forward.** Rebuild the known-good source under a new, higher release
   label and dispatch that. This is the only fleet-scale way back.
2. **Switch slots** when the other slot still holds the previous release (see
   `rollback.possible` above): `rauc status mark-active other && reboot`. No
   bundle is installed, so the floor is not involved.
3. **Per device, by an operator**, as root at a terminal:

   ```sh
   ssh -t root@<device> ga-rauc-install-older /mnt/data/tmp/<bundle>.raucb
   ```

   It shows the running and the bundle release, asks for the bundle release
   (or `none`) to be typed back, writes a one-shot token to
   `/run/ga-rauc-floor/allow-older` (root, 0700) and runs `rauc install`. The
   handler accepts the token for that release only, for 15 minutes, and
   deletes it. It does not reboot. Without a terminal it refuses — it is not a
   path for automation. An environment variable on `rauc install` cannot act
   as an override: the handler runs in the rauc service's environment.

Consequence for release labels: they must only grow. A bake that reuses an
older label produces a bundle that every device above that label refuses.

## The second-slot mirror: no fallback into a 1.5 slot after the 1.6 migration (Odoo #1750)

BOSv1.6 migrates persistent state one way (Supervisor `apps/` data root, `app_`
container names, Core 2026.10). After the 1.5 -> 1.6 OTA the other slot still
holds 1.5, so a bootloader fallback (3 failed boots) or an operator rollback
lands on an OS that cannot read the migrated state: a broken system, not a
rescue. After a soak the OTHER slot is given the release that runs.

**Scope (decision 2026-11-11).** Only when the other slot's `/etc/ga-release`
is on a LOWER major.minor than the booted one (1.5 beside 1.6). A 1.6.x slot is
never overwritten by another 1.6.y: a healthy fallback stays. An unreadable
other slot is skipped, not overwritten.

**Decision: `rauc install` is NOT used.** Measured on a real bundle
(`rauc info` of `bos_ihost-16.3.1.9_prod_20260727083535.raucb`; the manifest
template `manifest.raucm.gtpl` (`buildroot-external/ota/` on the 1.5 line, `haos/buildroot-external/ota/` in the HAOS submodule on the 1.6 line) adds `[image.spl]` and
`[image.boot]` whenever `BOOT_SPL=true`, which the iHost `meta` sets): the
bundle has four images, `boot` (boot.vfat) and `spl` (spl.img) both with an
`install` hook. `rauc install` would therefore rewrite the SPL region of the
boot disk (raw `dd`; since #1277 only when the bytes differ, see "The bootloader slot") and `cp -rf` over the SHARED boot partition
(`rauc-hook install_boot`). On a healthy device a power loss there can brick
BOTH slots. (Checked against the July bundle and the template; the rc12/rc13
bundles on the builder were not unpacked.)

The helper `/usr/sbin/ga-rauc-mirror-slot` (`ga-rauc-mirror-slot.path` ->
`.service`, request file in ga_manager's private data dir, ADR-0041) instead:

1. `rauc extract` the bundle (RAUC verifies signature and verity), then sha256
   of `kernel.img` and `rootfs.img` against the manifest digests;
2. `rauc status mark-bad <other>`: the slot leaves `BOOT_ORDER`, a half-written
   slot can never be booted;
3. `rauc write-slot` for the other kernel slot and the other rootfs slot only
   (raw write, no hooks, no bootloader change, no status update);
4. read the written bytes back, compare with the manifest digests;
5. `mark-good <other>`, `mark-active <other>`, then `mark-active booted`, retried
   with a read-back of `RAUC_BOOT_PRIMARY`; exit 6 only if it still is not the
   booted slot. (`mark-bad` removes a slot from `BOOT_ORDER` and `mark-good` does
   not re-add it, `bootchooser.c`, hence the pair; between the two the other slot
   already holds the same release.)

It never reboots. `rauc.db` is not updated by `write-slot`; the other slot's
release is read from its own `/etc/ga-release` (mounted read-only; a rootfs that
does not mount, or has no usable release, is its own verdict `skipped: other slot
unreadable: ...` with an err-priority log line, never a quiet skip).

**Re-check after the download, and the residual window.** The download can take
up to 15 minutes and `rauc write-slot` does not set RAUC's busy flag. An OTA that
finished meanwhile leaves `BOOT_ORDER` "other booted" with the NEW release in the
other slot; writing then would overwrite it and silently undo that OTA. So the
live gate runs again before `mark-bad`: the slow parts first (journal dump, mount
and read of the other slot), then the decisive ones (`rauc status`: booted slot
unchanged and good, primary still the booted slot; `ga-rauc-install` not
activating; RAUC `Operation` idle), so that only `mark-bad` follows directly after
them.

What this does NOT exclude: an OS install (`ga-rauc-install` OR Supervisor's
InstallBundle) that starts during the 1 to 3 minutes of the `write-slot` window
itself. `ga-rauc-install` is deliberately untouched (no lock: a wait there could
outlast its unit timeout and kill an OTA after the download, and it would not
cover InstallBundle anyway), so the normal OTA path of every device is
byte-identical to the 1.6 branch. Consequence of a collision: two writers on the
other slot's partitions; the read-back fails or the slot is left marked bad by
our `mark-bad`/RAUC's own, and the installing OTA may fail or leave that slot
unusable until the next install. Why it is acceptable: the mirror runs once per
device after the 1.5 to 1.6 OTA, on request after a 24 h soak, so the window is
rare; the bootloader falls back to the booted slot after `BOOT_x_LEFT` reaches 0;
a failed read-back leaves the slot bad and out of `BOOT_ORDER` and is reported
(`failed`, exit 5); and the booted slot is never touched.

One more consequence of that collision: if the OTHER writer is `rauc install`, its
own `mark-active` puts the freshly installed slot into `BOOT_ORDER` as primary
after our read-back failed, so a slot that our write corrupted could be booted.
Nothing in this feature protects against that; only the bootloader's 3-attempt
fallback (`BOOT_x_LEFT` reaches 0, then the other slot) does.

**What ga-rauc-slots reports for a mirrored slot.** rauc.db keeps the older
bundle for it. The helper records the verified write (release, bundle version,
digests, time) in `/mnt/data/ga-slot-written.json`; `ga-rauc-slots` overlays it
as `installed_release` / `installed_version` / `written_verified` and counts it
as a bootable ground, but only while RAUC has not installed into that slot since
(`installed.timestamp` not newer than the record). ga_manager passes
`installed_release` and `written_verified` through to `/info`.

**Preconditions (host, from RAUC's own status; the request cannot lift one).**
Release >= BOSv1.6 (1.5 is never touched); booted slot good; boot primary is
the booted slot; other slot readable and on a lower line; RAUC `Operation` idle
(covers Supervisor's InstallBundle; unreadable = failure, busy = skipped) and no
`ga-rauc-install` activating and no second mirror run (flock); booted slot
activated >= 24 h ago and uptime >= 1 h; free space. The bundle must be signed,
carry the running `[meta.ga] release`, and its manifest hash must equal the
booted rootfs's recorded bundle hash where rauc.db has one. Download: same
pinned endpoint and URL shape as `ga-rauc-install`, with connect/max-time and
speed limits so one download cannot eat the unit's budget; SIGTERM/INT cleans up
and restores the primary if we had touched it. The result file is written via a
root-only work dir and `rename`, so a symlink planted by the add-on is replaced,
never followed. A failed precondition is `skipped` (exit 0); later errors are
`failed` (exit 3..7, error level). Exit 6 reaches the fleet through the
fluent-bit tier-0 and tier-1 filters for the unit (gate fixtures S9/S10).

**Alternatives.**

| alternative | verdict |
|---|---|
| `rauc install` + `mark-active booted` (first version of this change) | rejected after review: rewrites SPL and the shared boot partition; power loss there can brick both slots. |
| `activate-installed=false` in `system.conf` | rejected: global; every normal OTA would stop switching slots (test MIR-53). |
| `dd` of the booted slot pair | rejected: no signature check; copies whatever the running media holds. |
| `rauc extract` + `write-slot` (chosen) | signature checked by RAUC, only the other slot's two partitions are written, bootloader state changes are explicit and read back. Cost: no rauc.db record for the write. |
| fm-only job | rejected as the sole mechanism: soak start and boot order are not visible in the add-on. The fm role is "when", not "whether". |
| autonomous timer | not shipped: it would write a slot with nobody asking. |
| reuse of the OTA bundle (LTE) | not done; the helper downloads again (follow-up). |

**Not done:** the fleet-manager trigger after the soak window; a device proof.

**Needs a device proof on K31 (staging):** (1) OTA 1.5 -> 1.6, wait the soak (or
run the helper by hand with `GA_MIRROR_SOAK_S=60 GA_MIRROR_MIN_UPTIME_S=60`, an
operator-only override a request cannot set); `rauc write-slot` on a real
partition, `rauc status mark-bad/good/active` and `BOOT_ORDER` as the stub
assumes (the stub encodes the source reading, not the device); (2) the other
slot then reads 1.6 and `mark-active other && reboot` boots it; (3) power loss
during the write: the booted slot boots again and the half-written slot is not
selected; (4) a second request is `skipped: same line`; (5) rootfs mount of the
other slot for the release read works on the iHost (erofs, read-only).

## The bootloader slot: written only when it differs (Odoo #1277, ADR-0047)

There is one bootloader per disk (`spl.0`, no A/B) and a RAUC rollback does not
restore it. The bundle carries it as `spl.img` with an `install` hook, so the hook
(`ota/rauc-hook`, `install_spl()`, GA patch `0114`) decides what happens to it:

| state of the disk against `spl.img`      | what the hook does                                    | exit |
|------------------------------------------|-------------------------------------------------------|------|
| every range equal                        | nothing is written, one log line says so; a marker left by an earlier write is removed | 0 |
| a range differs (or the disk is short)   | marker set, writes as before, `sync` + `drop_caches`, reads back from the media, verifies; marker removed | 0 |
| cannot be compared (no uncached read)    | marker set, writes once, `UNVERIFIED` on stderr, the marker stays | 0 |
| write error, or read-back differs        | the write is repeated, 3 attempts in all              |      |
| still wrong after 3 attempts             | loud last stderr line ("NOT verified ... do NOT reboot"), the marker stays | 14 |

**Ranges and reads.** The ranges are the ones the hook always wrote: GPT (the iHost;
the DSGW-210's hybrid layout is read as `gpt` by `sfdisk`) bytes 32768 up to the end of
`spl.img` (16 MiB, so sectors 64 to 32767); MBR the 440 bytes of boot code and bytes 512
to the end. They are compared with `dd iflag=direct` (else after `drop_caches`) into
`cmp -n`, never from the page cache and never through `/tmp` (15 MB on a device). Every
read uses 32 KiB blocks over the range rounded out to whole blocks, so the buffer is
page-aligned also in busybox `dd` (which silently drops O_DIRECT on EINVAL and uses an
unaligned buffer for blocks below the page size), and an image size that is no multiple
of 32768 never causes an unaligned read. The O_DIRECT probe opens the disk with the write
block size and writes nothing (`count=0`).

**Exit 14, the marker and the reboot guard.** Exit 14 aborts the install in RAUC;
`ga-rauc-install` reboots only after a successful `rauc install`. Before the first
write the hook puts `/mnt/data/ga-bootloader-unverified` on the data partition (boot id,
time); a verified write, or a read that finds the disk equal, removes it; exit 14 and an
unverifiable write keep it. `ga-bootloader-guard` reads it:

* the marker names the RUNNING boot: `active`. `ga-wifi-watchdog` and `ga-mesh-watchdog`
  refuse their reboot stage and say why (verdict `bootloader_unverified`).
  `ga-rauc-install` starts no new install for 6 h (status: "bootloader write not
  verified ... no new install before 21600s") and does not follow a failed install with a
  delta -> full second round. **Bound:** one write round (the hook's 3 attempts) per
  request, and one per 6 h while the marker belongs to the running boot.
* the marker names an EARLIER boot (a power cut in the middle of the write, the device
  booted again): `stale`. The bootloader as written has just been read by the boot ROM and
  U-Boot, so it boots; nothing is held, and the next OTA compares, repairs and removes the
  marker.
* the marker cannot be written (read-only or missing data partition): said loudly in the
  install log, the update goes on, and the guard is not armed for that write.

**Scope of the guard.** Reboots that do not ask `ga-bootloader-guard` are not held; every reboot call of ours in the rootfs overlay must ask it or be on the short, reasoned list of `scripts/check-reboot-paths.sh` (gate `tests/gates/reboot_paths`), and a later component that reboots the device must ask it too. The marker is advice to our own scripts, not a lock. The hold has no automatic upper bound (owner decision 2026-12-23): a held device keeps running and keeps controlling locally, and it is released by a verified write or by a restart from outside. The guard and the lockout exist only once this system runs: the first update onto it is still carried out by the installer and watchdogs of the system that is running then.

**What today's write does to the rest of the disk.** GPT: the header (LBA 1), the
entries (LBA 2-33) and the backup table are outside the range, so they are not
touched. MBR: the disk signature and the partition table (bytes 440-511) are outside
the range. Inside the range there is the bootloader and zero fill. The iHost
bootloader keeps no environment on the disk (`CONFIG_ENV_IS_NOWHERE`; RAUC's
BOOT_ORDER lives in the `hassos-bootstate` partition). The DSGW-210 U-Boot is built
with `CONFIG_ENV_IS_IN_MMC` (rock64 defaults: offset `0x3F8000`, size `0x8000`, inside the
range; device index 1, not the eMMC at index 0 - read from the built `.config`, not yet
checked on a device; the built config sets both `CONFIG_ENV_IS_NOWHERE` and `CONFIG_ENV_IS_IN_MMC`, and
which location U-Boot uses is not established here); no script or hook in this tree calls `saveenv`, so that area is
zero fill in `spl.img`. If a device ever did save an environment there, the comparison
reports a difference and the area is rewritten with zeros exactly as before; the skip
never preserves it.

**Why the bytes are stable.** U-Boot embeds its build time (the version banner
two or three times, the FIT timestamp in `u-boot.itb`, and on the DSGW-210 the FIT hash
over the U-Boot that carries the banner). `buildroot-external/uboot-reproducible.mk`
pins `SOURCE_DATE_EPOCH` for U-Boot's own build to a constant; nothing else in the image
gets a new timestamp. Measured between two released builds with different build times:

| board    | differing bytes | where                                                              |
|----------|-----------------|--------------------------------------------------------------------|
| iHost    | 24              | banner `0xe34e`, `0x197b4`, `0x846927` (18 B each, month and day kept); FIT timestamp `0x80004d` (3 B) |
| DSGW-210 | 56              | banner `0x24a89`, `0x897c49` (22 B); FIT timestamp `0x80004c` (4 B); FIT hash of U-Boot `0x8001a4` (32 B) |

The DSGW-210 has a fourth source that the table above does not show: TF-A's BL31 is linked into
`u-boot.itb`, prints `Built : HH:MM:SS, Mon DD YYYY` from `__TIME__`/`__DATE__`, and a FIT hash covers it
(`0x800310`, 32 B; the string at `0x8c797a`). It carries the time TF-A was last REBUILT in the build
tree (the released DSGW-210 bytes carry 2026-11-03, U-Boot's banner 2026-12-22), so a fresh bake changes
those bytes although U-Boot did not. `uboot-reproducible.mk` pins it too (`BUILD_MESSAGE_TIMESTAMP`,
computed from the same epoch, not from the clock).

Measured on two clean U-Boot builds of the same tree, built 3 to 5 minutes apart: without
the pin 14 bytes differ (iHost) and 38 bytes (DSGW-210: banner at `0x1ca9b`, `0x88fc5b`,
the 32-byte FIT hash at `0x7f81a4`); with the pin 0 bytes differ on both boards, also when TF-A is rebuilt between the builds (DSGW-210:
two builds with `arm-trusted-firmware-dirclean` in between, 75 s apart: identical).
A change of any real input (U-Boot version, patch, config fragment, rkbin or ATF blob,
toolchain) changes the bytes and so the next OTA writes: the hook compares bytes, not
versions. The constant is never changed per release; changing it rewrites every device once.

**The pin must reach the bytes that ship.** A bake reuses its output tree and Buildroot does
not track `UBOOT_MAKE_OPTS`, so a changed pin, patch, fragment or blob would leave the old
U-Boot in the image with every static check green (measured: a changed pin and `make uboot`
rebuilt nothing). Two mechanisms close that:

* `scripts/lib/pkg-inputs.sh` (`ga_pkg_inputs_uboot_*`, called by `ga_build.sh` in the update,
  partial and kernel modes): U-Boot is dircleaned when the fingerprint of its pin, patches,
  config fragments, blob versions and the pin makefile differs from the one recorded after
  the last good build.
* `scripts/check-bootloader-hash.sh`, run by `ga_build.sh` right after the Buildroot build and
  before any image: the sha256 of `images/u-boot-rockchip.bin` must equal the constant in the
  repo (`<board dir>/uboot-rockchip.sha256`). Different: the bake stops with one sentence, either
  "STALE U-Boot tree" (the epoch it was built with is not the pin: dirclean) or "the bootloader
  changed" (review it, update the constant in a reviewed commit). A bootloader change cannot
  ship unnoticed, and each such change is a write on every device.

**The finished artifacts.** `scripts/check-bootloader-shipped.sh` runs in every bake after the bundle and the image
are named: the bundle manifest's `[image.spl]` sha256, `spl.img` inside the bundle and bytes [32 KiB, 16 MiB) of the
disk image must equal one pinned sha256 of `spl.img` per board (`<board dir>/spl-img.sha256`); a missing bundle, image
or constant fails the bake. It sees what the checks on `u-boot-rockchip.bin` cannot: the bundle and the image as shipped.

**The first OTA after this change.** iHost: the build reproduces the bootloader of the released
1.6.x bundles byte for byte (`buildroot-ihost/external.mk` pins the banner epoch 1794511883
and, with `buildroot-external/uboot-fit-epoch/mkimage`, the FIT timestamp 1794511887: the released
build stamped the FIT by wall clock 4 s after the banner, which no single epoch gives). Measured on
the builder, U-Boot built from this tree: `u-boot-rockchip.bin` sha256 `6ccba8df7c29b5bd...`, and
the `spl.img` made from it (16 MiB, the binary at 32 KiB) sha256 `ad3e1c621590aae9...` = the
`spl.img` of the released bundles; a device that carries that bootloader gets no write at all.
Devices on an older iHost bootloader write once. DSGW-210: its own fixed value; a device on a
released or dev bootloader writes once (the FIT timestamp of that build was the wall clock, a few
seconds off the banner). That write is expected, not a fault; the equality is not faked.

**Checks.** `tests/gates/bootloader_shipped` (the finished bundle and image), `tests/gates/reboot_paths` (every reboot call asks the guard), `tests/gates/rauc_hook_spl` (CI: file-backed GPT, MBR and hybrid disks, busybox
and GNU tools, loop devices; every case watches the writes, not the result; the order write,
sync, drop_caches, direct read-back is read from one log; 30 mutations of the hook, run in
parallel, fail-fast), its real-RAUC `rauc_e2e.sh`, `tests/gates/bootloader_guard` and the OTAR-D16..D18
and MWD-90..93 cases (the guard), `tests/gates/uboot_reproducible` (static: the pin is a
literal constant) and `tests/gates/uboot_outcome` (the hash check and the U-Boot stamp, with
a stale tree as a must-fail fixture). The byte comparison of two real builds needs a toolchain
and runs on the build host: `scripts/check-uboot-reproducible.sh <ihost|dsgw210> <own work dir>`
(`--control` switches the pin off and must make it fail). The production hook has no test
seams: the gate runs a copy that differs in two literals (the marker path and the
`drop_caches` statement), asserted to occur in the live hook, and puts the disk in through
`findfs` / `lsblk` functions.

**Only a device can show:** that `iflag=direct` and the 32 KiB reads work on the real eMMC and
SD card with busybox `dd` (a loop device accepts unaligned buffers, so the test checks the
flags and block size on the command line, not the open flags); that `conv=fsync` and the
`sync` reach the media; that the read-back comes from the media (compare with a read after
`drop_caches`); the real write time; a power cut during the write and the boot afterwards
(including the stale marker); that the marker survives on the real data partition. Bench list:
PR description.

## Where it is proven

* `IMG-01` (build suite, `scripts/check-slot-pairs.sh`): the produced `.img.xz`
  has identical, non-blank slot pairs. Red on a pre-#349 bake, green after;
  self-tested on every PR by `tests/gates/slot_pairs/selftest.sh`.
* `SRC-23` (build suite): the layouts declare an image for both pairs.
* `PROV-11` (provisioning suite, device): the inactive kernel slot is not blank.
* `tests/gates/rauc_release_floor/selftest.sh` and `rauc_e2e.sh` (CI): the
  release floor both ways — handler verdicts, the override, build gate
  RFLOOR-01/02, and the handler behind a real `rauc service`.
* `tests/ga_tests/rauc_slots/test.sh`: SLOT-25..28 keep proving an empty slot is
  refused; SLOT-70..83 prove the mirror evidence red and green on fixtures;
  SLOT-46 (device) asserts the live rollback target is bootable; SLOT-61/62
  prove the suite wrote no device record.
* `tests/ga_tests/rauc_mirror_slot/test.sh` (CI): the second-slot mirror: must-skip,
  must-run, must-fail with the exit codes, no `rauc install`, and mutants of the
  LIVE helper that each turn their named guard test red. `tier0_ota_journal`
  carries the unit's log lines (S9/S10) and a no-mirror mutant.
