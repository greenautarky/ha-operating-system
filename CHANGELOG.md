# Changelog

All notable changes to the GreenAutarky OS (HAOS fork — `ghcr.io/greenautarky/{board}-homeassistant` + the iHost / KIB-SON image).

Versioning follows the upstream HAOS calver (`16.X.Y`) with a GA release
counter appended (`16.3.1.<N>` — `.1` was V1.1 fleet, `.2` is V1.2-clean,
etc.). The image filename `bos_ihost-16.3.1.<N>_<env>_<timestamp>.img.xz`
encodes the same tuple.

Earlier release history (pre-2026-05-27) is in the git log + the
[`ga-ihost-docs/RELEASE-*` docs](https://github.com/greenautarky/ga-ihost-docs).

---

## Unreleased (next release): two overlapping runs of the journal trail no longer lose a warning

- **Why:** `ga-journal-trail` runs every 2 minutes and again at shutdown. Two runs that overlap share their work files and cursors. On a bench device one warning never reached the trail and other lines were written twice (Odoo #2230).
- **What:** one run at a time (`flock`). A timer run that waits longer than 10 s leaves the events for the next tick. The shutdown flush writes in any case.
- **Tests:** `tests/gates/journal_trail` starts two runs at once and expects every event exactly once; without the lock that check fails.

## Unreleased (BOSv1.6.3, feat/1.6-haos18): a full /tmp no longer stops Docker from creating containers

- **Why:** on BOSv1.6.3-rc2 with `/tmp` completely full, `docker run` failed with `failed to create temp dir: mkdir /tmp/containerd-mount...: no space left on device` (Odoo #2112). Running containers and their health checks were fine, but the Supervisor could not have recreated an add-on.
- **Cause:** we had left `docker.service` without an entry because dockerd sets its own `TMPDIR`. It does so only after it has started. The containerd mount package inside dockerd reads `TMPDIR` once, at process start.
- **What:** `docker.service.d/20-ga-tmpdir.conf` sets `TMPDIR=/run/ga-docker-tmp`, as containerd already has. Only empty mount points are created there. Image layers and builds still use dockerd's own directory on the data partition.
- **Tests:** observed on K31 with a full `/tmp`: exit 125 before, exit 0 with the setting in place (set at runtime, then dockerd restarted). DGT-70 guards the file; DG-22 and DG-23 read the start environment of both daemons on the device.

## Unreleased (BOSv1.6.3, feat/1.6-haos18): greenautarky-site 2.18.4, parity with BOSv1.6.2

- **Why:** the 1.6.3 line pinned 2.18.1. That version refuses the PIN-only password reset that BOSv1.6.2 (2.17.3) has, and its first rooms sync can delete empty rooms a resident created.
- **What:** pin 2.18.4: the reset works again, the sync deletes only untouched Home Assistant defaults, the setup wizard has no dead ends after an interruption, and members that join the registry late are placed in their room.
- **Tests:** PW-02/PW-03 expect the reset to be on (they expected 403 before), and the device suite `pin_reset_device` comes over from release/1.6.2, on the device lane and in the host-suites self-test.
- iHost marker BOSv1.6.3-rc3.

## Unreleased (BOSv1.6.3, feat/1.6-haos18): ga-gm-host-release no longer runs into its start timeout at boot

- **Why:** since BOSv1.6.2 `ga-gm-host-release.service` ended with `Result: timeout` (15 s) at every boot, on both boards, and the Supervisor start waited for it (Odoo #2267). The script and its helper `ga-gm-host-fleet` each asked Docker for the Supervisor version, and each question waits up to 10 s while dockerd is still starting. The second question came with the fleet endpoint change (Odoo #2232). The `.path` unit wrote the release about a minute later, so ga_manager ended up with the right value.
- **What:** the script hands the directory it resolved to the helper (one question instead of two), and both units have 30 s.
- **Tests:** ENV-EP-10 counts the Docker calls of the real script with the real resolver; ENV-EP-11 reads the timeout of both live units.

## Unreleased (BOSv1.6.3, feat/1.6-haos18): the os-agent download is checked against a hash; the Go module floor hook is tested on the real packages before a bake

- **os-agent hash (changes what a bake accepts):** HAOS's os-agent package ships no hash file, so buildroot took `os-agent-1.14.0-go2.tar.gz` without checking it. `buildroot-external/patches/os-agent/os-agent.hash` now pins the tarball and `LICENSE`. A bake whose download differs stops at the download. The hash comes from two independent downloads that agree (the bake cache's copy of 2026-11-02 and a fresh CI download of 2026-12-24). When the HAOS submodule moves os-agent, this file must move with it.
- **Why the check:** a bake stopped 35 minutes in, in docker-cli's module floor hook, because `go-modfloor.sum` lacked one go.mod hash the floor set needs. Every pre-check was green: nothing ran `scripts/go-modbump.sh` on the real package sources.
- **What:** `scripts/check-go-modfloor-live.sh` runs buildroot's own `make <pkg>-patch` for every package `go-modfloor.mk` hooks (seven: containerd, docker-cli, docker-engine, netbird, os-agent, runc, telegraf). That covers the effective versions (container and runc floors included), the hash check of each download, the patches and the hook in strict mode, with the Go version the image builds with. It fails on an unreadable version, fewer than seven packages, a hook that did not run, failed, judged none of the floored modules or (NetBird) did not read its extra floor file, a download without a hash check (only netbird, a git commit pin, is exempt) or the wrong Go. `.github/workflows/go-modfloor-live.yml` runs it on pull requests that change an input (about 6 minutes); it is deliberately not a required check. `tests/gates/go_modfloor_live` (lint) keeps the package list and the path filter honest on every change.
- **Differences from a bake (documented in the script):** the pre-built Go of the same version instead of the source bootstrap, no cross toolchain, ccache off.
- **Limits:** iHost configuration only (the DSGW-210's own local.mk, defconfig and docker-engine patch copy are not read); nothing is compiled, so a floor bump that breaks the build still passes; Go packages without a hook (tempio, for example) are not seen.
- **Proof:** red with one `go-modfloor.sum` line removed (only docker-cli, naming `golang.org/x/crypto@v0.60.0/go.mod`); green on all seven packages with Go 1.27.3.

## Unreleased (BOSv1.6.3, feat/1.6-haos18): Go 1.27.5 and newer Go modules for NetBird, Docker, Telegraf and os-agent

- **Why:** the image scan of BOSv1.6.3-rc2 stopped the build: NetBird embedded grpc-gateway 2.26.3 (CVE-2026-37236, critical).
- **Go 1.27.3 -> 1.27.5** (fixes in the standard library), **x/net 0.64.0** (CVE-2026-97044) with x/crypto 0.60.0, x/text 0.44.0 and x/mod 0.42.0, **grpc-gateway 2.29.0** in NetBird.
- **Telegraf** is built without the source of its `github` input. The plugin was never part of our binary, but it blocked the x/crypto update.

## Unreleased (BOSv1.6.3, feat/1.6-haos18): /tmp is watched, cleaned up and larger; containers no longer depend on it (Odoo #2112)

- **Why:** on a field device (2026-12-11) one forgotten 15 MB file filled `/tmp`. runc's helper writes there, so every container health check failed and the Supervisor restarted Zigbee2MQTT every 5 minutes. `ga_disk_guard` only looked at `/mnt/data`. A bench test the same day showed it is worse: with `/tmp` full no container can be created at all.
- **`ga_disk_guard`:** `/tmp` is handled by one rule only (the old age rule for `/tmp` is gone). From 70 % it reports once; from 90 % it deletes regular files older than 1 h (10 min from 98 %) that no process has open or mapped, largest first, until it is below 70 %. Each file is logged with name, size and age. Never touched: `systemd-private-*`, `lost+found`, other mounts below `/tmp`, sockets, links and what they point to, names with a line break. Right before each delete the file is checked again (same plain file, no linked directory, a fresh look at the open files). The `/tmp` part runs first (a full `/tmp` stops every container start; a low `/mnt/data` only degrades), with a 30 s budget and at most 5000 candidates per run (one `stat` call for many files, a time limit around the scan). The `/mnt/data` part has a 90 s limit around every `find` and `journalctl`. Together at most 163 s inside the unit's `TimeoutStartSec=180s`. The log says only what is true when a budget or the candidate limit ends a run.
- **Clock:** age is the modification time. The guard waits until the system has been up for the minimum age, ignores files older than the uptime (clock change after boot) or dated in the future, and never touches an open file. A small forward clock step (NTP, smaller than the uptime) makes young files look older than they are; the minimum age, the open-file check and the fresh check before every delete still apply.
- **Containerd and its shims get their own temp directory** (`TMPDIR=/run/ga-docker-tmp`, made by tmpfiles.d). Read from the source at the pinned versions (containerd 2.3.9, runc 1.4.5, go-runc 1.1.0): the shim creates runc's process file and console socket with `os.CreateTemp(os.Getenv("XDG_RUNTIME_DIR"), ...)`, which falls back to `TMPDIR` when `XDG_RUNTIME_DIR` is empty, and shims and runc inherit containerd's environment. `docker.service` needs its own entry as well, see the dockerd section above.
- **All runtime scripts that used `/tmp` use `/run`** (both boards, the OTA delta hook, the DSGW-210 LTE query). The crash-bundle collector falls back to `/tmp` only when `/mnt/data` cannot be written. A test fails when a runtime script writes to `/tmp` again (including BusyBox `mktemp -t`).
- **`ga-firewall-gate`** replaces the ruleset in one nft transaction. The new file must be complete and the kernel is asked for the table before it is reported as loaded. If the new ruleset does not load, the active one stays (`source: kept-previous`). The rules are unchanged: for both boards the kernel's ruleset is identical before and after (real nft in a network namespace).
- **Reported:** a cleanup is one entry in the common watchdog log (`ga-watchdog-log`, #1282; at most one per hour), read by ga_manager (greenautarky/ga_manager#458). Without #1282 the guard logs one notice line and skips the entry.
- **`ga-host-stats`:** new field `tmp` (usage, biggest file) for ga_manager's check `system.tmp`. The scan is bounded (8 s) and a bad value can only turn `tmp` into null.
- **`/tmp` is 64 MB instead of 16 MB**, through a drop-in for `zram-tmp.service`, no upstream patch. zram takes memory only for what is written.
- **Proof:** `tests/ga_tests/disk_guard_tmp` (47 checks, the live scripts, a real 15 MB `/tmp`, real nft in a network namespace; it prints executed and skipped counts and fails if a firewall case would not run). On a device (2026-12-11, first version of the guard, one iHost) the guard deleted the aged file and `docker exec` worked again. Everything else is host-tested only; the bench steps are in the PR.

## Unreleased (BOSv1.6.3, feat/1.6-haos18): the OS update writes the bootloader only when it differs from the disk (Odoo #1277, ADR-0047)

- **Before:** `install_spl()` in the RAUC hook wrote `spl.img` onto the boot disk (GPT: from sector 64, 32704 sectors) on every OS install, also when the bootloader was unchanged. There is one bootloader copy and a RAUC rollback does not restore it. Two clean U-Boot builds also differed from each other (build time in the version banner, the FIT timestamp, and on the DSGW-210 the FIT hash over it): 24 bytes (iHost) and 56 bytes (DSGW-210) between released builds, 14 and 38 bytes between two clean builds of one tree.
- **After:** GA patch `0114` (`buildroot-external/patches-haos/`) makes the hook compare exactly the ranges it would write (GPT: from sector 64 to the end of `spl.img`; MBR: the 440 boot-code bytes plus sector 1 to the end) with `spl.img`, reading the media itself (`dd iflag=direct`, else after `drop_caches`) in 32 KiB blocks over whole blocks. Equal: nothing is written, one log line says so. Different, or not comparable: written as before, `sync` + `drop_caches`, read back from the media and verified, up to 3 attempts; still wrong after that is a loud last stderr line and hook exit 14 (RAUC aborts the install). If no uncached read exists, the write happens and `UNVERIFIED` is announced. The same code serves every board that ships the hook; it has no environment overrides. The O_DIRECT probe opens the disk (`count=0`, nothing written) instead of dd's stdout.
- **Unverified-write marker and reboot guard:** `/mnt/data/ga-bootloader-unverified` (boot id, time) is set before the first write, removed after a verified write or an equal read, and kept after exit 14. `ga-bootloader-guard` reads it: while it names the running boot, `ga-wifi-watchdog` and `ga-mesh-watchdog` hold their reboot stage (verdict `bootloader_unverified`), and `ga-rauc-install` checks it BEFORE it downloads anything: it makes no delta -> full second round after a failed install and starts no new install for 6 h, and it deletes no staged bundle or partial file because of it (the status error says why). A marker of an earlier boot (power cut in the middle of the write, device booted since) blocks nothing; the next OTA repairs and removes it. An unwritable marker is announced and does not block the update. The hold has no automatic upper bound (owner decision 2026-12-23). Reboots that do not ask the guard are not held; `tests/gates/reboot_paths` lists every reboot call in the rootfs overlay and fails on one that neither asks the guard nor is on its short, reasoned list, and a later component that reboots must ask it. The guard and the lockout exist only once this system runs: the first update onto it is still carried out by the installer and watchdogs of the system that is running then.
- **Reproducible bootloader:** `buildroot-external/uboot-reproducible.mk` sets `SOURCE_DATE_EPOCH` (constant, `1797984000`) for U-Boot's own build only (`UBOOT_MAKE_OPTS`), and the same time as `BUILD_MESSAGE_TIMESTAMP` for TF-A on the DSGW-210 (BL31 sits in the bootloader and carries the time TF-A was last rebuilt); no other timestamp in the image changes. Any real input change (version, patch, config fragment, rkbin/ATF blob, toolchain) still changes the bytes, and the hook compares bytes.
- **The pin reaches the shipped bytes:** `ga_build.sh` dircleans U-Boot on a reused tree when the fingerprint of its pin, patches, fragments, blob versions or the pin makefile changed (`scripts/lib/pkg-inputs.sh`), and right after the Buildroot build compares the sha256 of `u-boot-rockchip.bin` with a per-board constant (`<board dir>/uboot-rockchip.sha256`, `scripts/check-bootloader-hash.sh`): a stale tree or a bootloader that really changed stops the bake with one sentence.
- **The finished artifacts:** `scripts/check-bootloader-shipped.sh` (every mode, after the images are named): the bundle manifest's `[image.spl]` sha256, `spl.img` in the bundle and bytes [32 KiB, 16 MiB) of the disk image must equal one pinned sha256 of `spl.img` per board (`<board dir>/spl-img.sha256`); a missing bundle, image or constant fails the bake.
- **Result:** two clean builds, minutes apart, now differ in 0 bytes on both boards; against an unpinned build only the banner, FIT timestamp and FIT hash bytes differ.
- **iHost reproduces the installed bootloader:** `buildroot-ihost/external.mk` pins the banner epoch `1794511883` and the FIT timestamp `1794511887` (`buildroot-external/uboot-fit-epoch/mkimage`, a 12-line wrapper binman puts first on PATH: the released build stamped the FIT 4 s after the banner). U-Boot built from this tree gives `u-boot-rockchip.bin` sha256 `6ccba8df7c29b5bd...` and an `spl.img` of sha256 `ad3e1c621590aae9...`, the one in the released bundles: a device that carries that bootloader gets no bootloader write from the OTA. Reviewed separately (last commit of the PR); the DSGW-210 keeps its own fixed value.
- **Behaviour:** the first OTA onto this release writes the bootloader once on a device whose bootloader differs from the one this build produces (iHost: none on the released 1.6.x bootloader; DSGW-210: one write on a released or dev bootloader); after that an OTA that carries the same bootloader does not touch it. A U-Boot version bump (#924) is not part of this.
- Tests: `tests/gates/rauc_hook_spl/selftest.sh` (file-backed GPT/MBR/hybrid disks and loop devices, dash+GNU and busybox ash+applets; writes are watched via a dd shim, file mtime and the kernel's written-sector counter; the order write -> sync -> drop_caches -> direct read is read from one log; 30 mutations of the live hook (run in parallel, fail-fast)), `tests/gates/rauc_hook_spl/rauc_e2e.sh` (real RAUC), `tests/gates/bootloader_guard`, `tests/gates/uboot_outcome` (hash check and stamp, stale tree as must-fail), `tests/gates/uboot_reproducible` (static pin check), OTAR-D16..D18 and MWD-90..93, `scripts/check-uboot-reproducible.sh` (builder: two builds, byte compare, `--control`). Design and what only a device can show: `docs/RAUC-SLOTS.md`, "The bootloader slot".

## Unreleased (BOSv1.6.3, feat/1.6-haos18): the uplink ladder reacts faster - re-check after the first failed tick, carrier loss, held Ethernet after a cable return (Odoo #2373)

All numbers below are for the shipped values (`GA_UPLINK_FAILOVER=1`, re-check on, 30 s between the two Ethernet strike probes, 8 s Wi-Fi rescan wait, 10 s modelled for a connection to come up), simulated, not observed on a device.

- **Before:** three strikes on 120 s ticks = 4 min of confirmation; a pulled cable was noticed at the next tick (up to 2 min) and, with no second route up, waited for three more.
- **After, re-check:** a tick that fails but is below the strike threshold re-checks after 60 s inside the same run (`GA_LADDER_RECHECK_S`, `GA_LADDER_RECHECK=0` turns it off): the same three forced checks, 2 min apart instead of 4; a healthy tick is untouched. Wi-Fi without internet, dongle works, NetworkManager verdict fresh: on the dongle in 140 - 211 s instead of 260 - 331 s (with the shipped 600 s NetworkManager check the cache term of up to 600 s stays).
- **After, carrier loss:** a wired carrier loss with no default route left skips the threshold wait, and the new NetworkManager dispatcher script `50-ga-uplink-ladder` starts one ladder run 3 s after the wired interface goes down with carrier 0 (30 s debounce; our own `connection down` does not fire it). A loss that falls into the tail of a run (cable in at its start) gets one more pass in that run: systemd drops a start request while the unit runs. Cable pulled with no second route up: on the modem in 13 s instead of 253 s.
- **After, held Ethernet:** when the wired carrier comes back while the device has NO working internet and an Ethernet profile is held back (park cooldown, tried-bar, old probe score), those are dropped at once. Where a spare carries the device nothing is released early. It is a trial: if it fails (cable back, upstream still dead) there is no further early release for that profile for 60 min (`GA_LADDER_CARRIER_BLOCK_S`), a trial that succeeds clears the block, at most one early release per 10 min. Reached with the shipped failover whenever the metric failover hands over to the rung logic (e.g. a second rung that does not work): cable replugged and healed with the modem not working, back on Ethernet in 73 s instead of 310 - 433 s. A shortcut that found no spare leaves no strikes behind. Numbers read from state files are plain decimals of at most 10 digits, anything else counts as absent and the file is rewritten (a value like `0089` no longer aborts a run).
- **Not observed on a device.** The dispatcher path (NetworkManager calling `50-ga-uplink-ladder` on a real cable pull, the start not being rate-limited, systemd dropping a start while the unit runs) has only been exercised against a simulation and a static check of the image chain (`scripts/check-nm-dispatcher.sh`, run by `ga_build.sh` step 11e on every bake). Bench steps, both boards: pull and replug the cable 10 times in a minute and read `systemctl status ga-uplink-ladder` and the journal (one start per 30 s, no failed unit); pull the cable with the second uplink up (expect one `SWITCH ... observed` within about 15 s) and with it down (expect the switch within one run); on the DSGW-210 repeat with the modem profile taken down by hand. iHost: Ethernet enabled by the fleet manager, Wi-Fi as the second uplink.
- **Unchanged on purpose:** how fast the ladder learns that a non-metered Wi-Fi is dead still depends on NetworkManager's own check (`interval=600`); that is a separate decision. The metered rung is not probed more often than before. The slow return to a healed Ethernet while a spare carries the device is the existing anti-flap wait and stays.
- Tests: `tests/ga_tests/uplink_ladder/matrix/timing.py` (T1..T6b in seconds on a simulated clock, shipped defaults, real dispatcher script, mutants), `SPEED-01..03` and `CARRIER-*` in `tests/ga_tests/uplink_ladder/test.sh` with `carrier_mutants.py` (every guard broken once, its own check must go red), the CI-sample matrix once per-tick and once with the re-check ON (`known-findings-recheck.txt`). The tick-based suites (unit, legacy matrix) run with `GA_LADDER_RECHECK=0`: their stub world cannot change inside a run.

## Unreleased (BOSv1.6.3, feat/1.6-haos18): runc floor 1.4.4 -> 1.4.5 and containerd floor 2.3.7 -> 2.3.9

- **Before:** the floors built runc 1.4.4 (GHSA-xvf6-j2xc-68w3 / CVE-2026-151720, high: the `tmpcopyup` mount option followed symlinks while copying the mountpoint; fixed in 1.4.5) and containerd 2.3.7 (CVE-2026-156993 high: checkpoint restore executed a host binary named in the checkpoint; CVE-2026-53490 low: SSRF/token reflection on image pulls; CVE-2026-156994 medium: unbounded goroutines on repetitive manifests; all fixed in 2.3.9).
- **After:** `GA_RUNC_VERSION_FLOOR = 1.4.5` (`runc-floor.mk`, `runc-floor/runc.hash`) and `CONTAINERD:containerd:2.3.9` (`container-floor.mk`, `patches/containerd/containerd.hash`); gate pins, gate self-test fixtures and the lint step name follow.
- **runc patches (HAOS 0001..0006):** unchanged. 1.4.4 -> 1.4.5 touches `rootfs_linux.go`, `standard_init_linux.go`, `go.mod`/vendor (drops `mrunalp/fileutils`) and none of the files the patches edit; all six apply to 1.4.5 with no offset and no fuzz. The module floors (x/net etc.) are still needed for both packages and the pre-/post-patch hooks run through.
- **Behaviour:** runc `tmpcopyup` no longer follows paths, depth limit about 500 levels, FIFOs and sockets are copied. containerd 2.3.9 enforces a destination policy by default in the daemon transfer service, local CRI pulls and `ctr` (private/loopback registry destinations are refused); the Docker engine pulls with its own resolver through the containerd library, where screening is opt-in.

## Unreleased (BOSv1.6.3, feat/1.6-haos18): Docker engine and CLI floor 29.9.3 -> 29.10.2 (Odoo #2204, GHSA-vfmq-r373-x89f)

- **Before:** the container floor built docker-engine/docker-cli 29.9.3, inside GHSA-vfmq-r373-x89f (CVE-2026-135124, medium: a race in `docker cp` into a running container lets a process in that container make a read-only bind mount writable while the copy runs; fixed in 29.10.1).
- **After:** `DOCKER_ENGINE` and `DOCKER_CLI` floor `29.10.2` in `buildroot-external/container-floor.mk` (newest stable 29.10 release, 2026-12-10; it also carries the fixes of 29.10.0 and 29.10.1: moby/sys uid/gid file parsing CVE-2026-135844, Go 1.27.5 runtime, x/net, x/crypto, gRPC, BuildKit 0.35.2). The floor still switches itself off once the buildroot submodule pins a higher version. Hash files name the new archives; the gate pins (`MIN_DOCKER_*`) and the gate self-test follow.
- **Bridge-subnet patch (HAOS 0001):** unchanged; it applies to 29.10.2 with line offsets only and no fuzz (the mirror pins stay valid). Verified by running the upstream iptabler and nftabler test suites against patched 29.9.3 and patched 29.10.2: the same sub-tests differ from upstream expectations (193 iptabler, 577 nftabler) with the same rule lines (the per-endpoint `DROP` becomes one subnet-wide rule: `ACCEPT lo` + `DROP ! -i bridge` for iptables, one `iifname != { lo, bridge } drop` for nftables); unpatched 29.9.3 and 29.10.2 both pass both suites.
- **Not changed:** containerd 2.3.7 and runc 1.4.4 (the engine's own CI uses containerd 2.4.3 / runc 1.5.3; the skew existed with 29.9.3 and is unchanged). `daemon.json` keys shipped (`log-driver`, `log-opts`, `data-root`, `bip`, `ipv6`) and the daemon flag `--feature containerd-snapshotter` are all still valid in 29.10.2.

## Unreleased (BOSv1.6.3, feat/1.6-haos18): DSGW-210 kernel 6.18.54 -> 6.18.71 (security point release, same longterm branch)

- **Kernel 6.18.71** (kernel.org longterm, newest 6.18.y on 2026-12-23, one point release ahead of HAOS dev's 6.18.70; tarball sha256 `d11c81147c62c5e79497a5b21c53e157cc76ffca768b677f52d8433664896536` from `v6.x/sha256sums.asc`, the downloaded file and Buildroot's own check hash the same). 17 point releases (6.18.55 .. 6.18.71, 10081 commits). `linux.hash` and `linux-headers/6.18.71/linux-headers.hash` carry the new tarball hash; the license-file hashes are unchanged. Same config recipe: the final kernel config differs from 6.18.54 in 15 options, all derived (new arm64 CPU-erratum workarounds, `CC_OPT_INLINE_MEMSET`, `CRYPTO_KRB5/KRB5ENC/SHA1` m -> y because the built-in SunRPC GSS now selects the Kerberos crypto library, `QRTR` n -> m because ath11k selects `QRTR_SMD`, two options removed with their drivers). Image 33171968 -> 33176064 bytes, 3510 -> 3508 modules, no compiler warning in either, the out-of-tree modules `ga-wlan-platdata` and `v4l2loopback` build against the new tree. The device tree differs in one string: the SoC's unused HDMI sound card is renamed "HDMI" -> "RK3328 HDMI" upstream (this unit has no audio stack); every io-domain supply is identical.
- **Patches:** GA 0006..0008 (bq25890) apply unchanged (`--fuzz=0`, no offset). **HAOS `0002-vlan-restore-HW-VLAN-tag-insertion` is dropped**: the same fix is in 6.18.61 (stable commit `3d0d2b4ad54f`) and `patch -R --dry-run` applies on 6.18.71. Buildroot reads `patches/linux/<kernel version>/` instead of the flat `patches/linux/` when that directory exists, so `buildroot-dsgw210/patches-haos/linux` is now a real directory with `6.18.71/0001` (ipv6 reachability option) only, byte-identical to HAOS 18.4. Measured with real Buildroot (`make linux-patch`): before 5 patches, this change 4 patches, the bump without the mirror change stops at the HAOS 0002 patch. `scripts/dsgw210/check-haos-patch-mirror.sh` pins that layout, and now also requires that `linux.hash`, `linux-headers/<version>/linux-headers.hash` and the `external.mk` path name the defconfig kernel: this Buildroot does not enforce the tarball hash (`BR2_DOWNLOAD_FORCE_CHECK_HASHES` off), so a stale hash file used to pass silently (the "fails loudly" comment in `external.mk` is corrected). Self-test 18 cases.
- **CVE effect (measured 2026-12-23, kernel.org `vulns.git`, version-range match only; no reachability, no config or code-path check):** of the records with a `.c`/`.S` file compiled into this build, 2588 match 6.18.54 and 82 match 6.18.71, so 2506 fewer (6.18.70, the HAOS dev kernel: 89); 70 records name no `.c`/`.S` file and are not counted.
- **Behaviour changes that need a device test** (see the PR): the RK805 power-off handler runs in the atomic power-off phase (6.18.65), interacting with the bq25890 battery-off handler of patch 0008; rtw88 TX-report timeout 500 -> 2500 ms for the SDIO Wi-Fi and RX-descriptor validation; `btrtl` now returns errors from failed register reads (UART Bluetooth); dw_mmc DMA cleanup in the busy state; `f_ecm` no longer notifies from `set_alt` and `u_serial` port lifetime (USB-C serial console, ECM/RNDIS gadget); usb-serial core fixes (LTE modem path); cpufreq core suspend/resume handling; TCP SYN MSS advertised from the learned PMTU again (revert, 6.18.63).
- Not changed: iHost kernel (separate pin and PR), U-Boot, boot.scr, RAUC hook, add-on pins, release marker, the held dw_mmc patch (`patches-held/`).

## Unreleased (BOSv1.6.3, feat/1.6-haos18): iHost kernel 6.12.115 -> 6.12.123 (security point release, same longterm branch)

- **Kernel 6.12.123** (kernel.org longterm, newest 6.12.y on 2026-12-23; tarball sha256 `392e4f76ff9c70efabf4dc6d35ed340934b8b8c58e1c02fe8e19c53d842d37d5` from `v6.x/sha256sums.asc`, the downloaded file hashes the same). Eight point releases (6.12.116 .. 6.12.123, 6654 commits). Same config recipe: the final kernel config differs from 6.12.115 in exactly one option (`RTC_HCTOSYS_TIME32_LIMIT=y`, new in this branch, default y: an RTC date after 19 Jan 2038 is rejected when the system clock is initialised). Same 432 modules, same compiler warning set, zImage 9333016 -> 9364688 bytes, both DTBs byte-identical to the 6.12.115 ones (all nine io-domain supplies identical, also in the `vccio5` 3.3 V derivative).
- **Patches:** GA 0001..0006 apply unchanged (offsets only, `--fuzz=0`). **HAOS `0002-vlan-restore-HW-VLAN-tag-insertion` is dropped**: the same fix is in 6.12.117 (stable commit `04858d29d3f0`), `patch -R --dry-run` applies on 6.12.123 and the code in `vlan_dev.c` is identical to the patched 6.12.115 tree. Buildroot reads `patches/linux/<kernel version>/` instead of the flat `patches/linux/` when that directory exists, so `buildroot-ihost/patches-haos/linux` is now a real directory with `6.12.123/0001` (ipv6 reachability option) only, byte-identical to HAOS 18.4; before, the flat HAOS set (0001 + 0002) was used and 0002 would stop the build on the new kernel. `scripts/ihost/check-haos-patch-mirror.sh` pins that layout (directory named like the defconfig kernel, exact content, upstream listing and sha) and its self-test has six new cases.
- **CVE effect (measured 2026-12-23, kernel.org `vulns.git`, version-range match only; no reachability, no config or code-path check):** of the records with a `.c`/`.S` file compiled into this build, 1090 match 6.12.115 and 141 match 6.12.123, so 949 fewer; 41 records name no `.c`/`.S` file and are not counted.
- `expected.env` declares 6.12.123 (OSI-02). `patches/linux/linux.hash` and `patches/linux-headers/linux-headers.hash` pin the tarball sha256 (kernel.org sums file, signature verified); the mirror check holds them to the defconfig kernel and `EXPECTED_KERNEL_DSGW210` is declared too.
- **Behaviour changes that need a device test** (see the PR): stmmac RX path is now zero-copy (6.12.122, with the ARM32 alignment fix in the same release); rtw88 TX-report probe timeout 500 ms -> 2500 ms for non-PCIe (SDIO) chips and zeroed TX padding; dw_mmc DMA cleanup in the busy state; dwc3 gadget End-Transfer series; cpufreq core suspend/resume handling; TCP SYN MSS advertisement from the learned PMTU again (revert, 6.12.118); `namei` overmount reveal protection reverted (6.12.117).
- Not changed: DSGW-210 kernel (separate pin and PR), U-Boot, boot.scr, RAUC hook, add-on pins, release marker.

## Unreleased (BOSv1.6.3, feat/1.6-haos18): the uplink ladder repairs a stuck link; one gate and one log for hard watchdog actions (Odoo #2112)

**State:** reviewed and tested on a simulated device; the 2026-12-11 device run was with an older version (see the PR). Both boards.

- **New last rung of `ga-uplink-ladder`.** No default route for 15 min (counted by uptime, not by the number of runs, so the faster ladder of Odoo #2373 does not shorten it) and nothing else helped: reload the Wi-Fi driver and connect (only if the radio is stuck; not if the router is off, not if Wi-Fi is switched off, not if no Wi-Fi profile exists), or Ethernet link down/up (only if Ethernet is enabled and has a carrier). Still stuck 10 min after THAT attempt (a driver reload or an Ethernet reset; a soft reconnect does not make a reboot due) and the radio still stuck: reboot. A radio that hears no network at all (which a router that is off in a house without neighbours looks like) is reloaded, but rebooted only after 12 h. Connected but no internet for 30 min and no other way out: one soft reconnect of that connection (not for the built-in modem). The round repeats every 6 h while the outage lasts.
- **New `ga-recover`: the only place that reloads a driver, resets a link or reboots for a network fault.** Before every action: no OS install or shutdown under way, no other recovery running, the same action not within 30 min, a log entry written first. Before a reboot, also: not switched off for this device (`GA_RECOVER_REBOOT=0`, or the marker `ga-no-auto-reboot` in ga_manager's data directory; if that directory cannot be found the switch cannot be read and there is no reboot); the bootloader guard of Odoo #1277 (`ga-bootloader-guard`, when present on the system) does not report an unverified write, asked again right before the reboot together with the OS-install check; the clock has been set by the time server in this boot; the reboot record is readable and on disk. At most one reboot per 24 h and three in a row over all watchdogs; the record is forgotten after 3 days without a reboot and with a healthy uplink. A reboot that is held at the last moment leaves no record behind. A reboot held for an unusual reason (clock not set, switch unreadable, record damaged or future-dated, bootloader guard) is written to the watchdog log once per episode as `reboot-held`, closed as failed; it is not a reboot. The driver unload and load are bounded (20 s each, one retry of the load, the module name is saved before the unload), run without the recovery lock, and `ga-uplink-ladder.service` / `ga-wifi-watchdog.service` got start timeouts (720 s / 300 s) that fit the longest legal run. The unit lint (`scripts/check-unit-refs.py`) now refuses a trailing comment on any directive of any shipped unit on both boards: systemd ignores such a directive (a comment after `TimeoutStartSec=` had switched the limit off). The hard-attempt mark of the ladder ends with the outage (a route back clears it).
- **Behaviour change for `ga-wifi-watchdog`:** it asks for the reboot only after a reload that was really done or tried (not when `ga-recover` held it), it uses `ga-recover`, so its reboot limit goes from 3 per 6 h to the common one, it no longer reboots during an OS install, and it now also runs on the DSGW-210.
- **New `ga-watchdog-log`:** every action and its result, kept on `/mnt/data`, published as `/share/ga-watchdog-actions.json`, read by ga_manager (greenautarky/ga_manager#458). Words are limited to 64 characters because ga_manager rejects the whole file otherwise.
- Not changed: storage, kernel and hardware watchdogs; the steps of `ga-mesh-watchdog` (its reboot step stays off, it shares the reboot record).
- Tests: `tests/ga_tests/link_repair` (LR-01..115, 87 checks, one simulated device with a clock, a radio, a cable, a driver and a reboot), `tests/ga_tests/wifi_watchdog` (WW-01..08, the real escalation of `ga-wifi-watchdog`), `tests/ga_tests/watchdog_log` (WDLOG-01..14), build test WIFI-15, `mesh_watchdog` MWD-94/95.

## Unreleased (BOSv1.6.3, feat/1.6-haos18): OS delta bundles in the installer (ADR-0056, Odoo #1322)

`ga-rauc-install` first asks the store for `haos_<board>-<version>.delta-from-<running release>.raucb`: a signed bundle with xdelta3 patches against the running rootfs and kernel. Without one (404) the update runs as before. A probe that fails for any other reason gets one try, then the full bundle follows without a pause. A delta is only taken from the slot of the requested release, its download resumes after a reboot, and a refused delta is skipped only until another file is published under its name. Any delta failure installs the full bundle in the same run; `ga-rauc-install.delta.json` says which payload was used and why. `GA_OTA_DELTA=0` switches it off. The first possible delta is 1.6.3 to the next release; no release publishes delta bundles yet. Generator: `scripts/ota-delta/make-delta-bundle.sh`. The delta hook now checks both running slots, the decoder, the memory cap and the page cache in `install-check`, and decodes each patch once under the memory cap to the signed target hash (nothing is written), all before RAUC marks a slot bad or touches the boot files; a wrong base or a broken patch no longer costs the device its second slot (#2285). It also refuses a decoder that is not built for the board (ELF machine by the RAUC compatible) or that differs from the `decoder_sha256` / `decoder_arch` of the signed manifest (reasons `decoder_arch`, `decoder_hash`).

## Unreleased (feat/1.6-haos18): second-slot mirror after the 1.6 soak (Odoo #1750)

- **New host helper `/usr/sbin/ga-rauc-mirror-slot` (+ `ga-rauc-mirror-slot.path/.service`).** After the 1.5 -> 1.6 OTA the other RAUC slot still holds 1.5; a fallback there is a broken system (one-way migrations). On request from ga_manager the helper writes the running release into the other slot **only when that slot is on a lower major.minor**, using `rauc extract` + `rauc write-slot` for the other slot's kernel and rootfs only. It deliberately does not use `rauc install`: a full iHost bundle also carries `spl` and `boot` images with install hooks, which would rewrite the SPL region and the shared boot partition. The other slot is kept out of BOOT_ORDER while written, the bytes are read back, and the boot primary is restored with retry and read-back (exit 6 only if that fails). Preconditions (1.6+, good slot, no armed switch, RAUC idle, >= 24 h since activation, >= 1 h uptime, bundle release and manifest hash) are checked on the host; failures are exit codes 3..7 and `failed` in `ga-rauc-mirror-result.json`. Never reboots. The unit is in the tier-0 and tier-1 fluent-bit filters. The preconditions run AGAIN right before the write (the download can take 15 min and write-slot does not set RAUC busy: an OTA finishing meanwhile must not be overwritten). `ga-rauc-install` is untouched; the residual window (an OS install starting during the 1-3 min write) is documented. An unreadable other slot is its own loud `skipped` verdict. The verified write is recorded and `ga-rauc-slots` shows it (`installed_release`, `written_verified`) instead of the stale rauc.db version. Not shipped: the fleet-manager trigger. Design and the K31 proof list: `docs/RAUC-SLOTS.md`.
- Tests: `tests/ga_tests/rauc_mirror_slot/test.sh` (MIR-01..82; mutants of the live helper), `tests/ga_tests/rauc_slots/test.sh` (SLOT-90..98), `tests/gates/tier0_ota_journal` (S9/S10, no-mirror mutant).


## Unreleased (BOSv1.6.3, feat/1.6-haos18): kernel panic and hang evidence survives a reboot on both boards - pstore/ramoops, hang panic, collector (Odoo #2101)

- **Before:** the iHost kernel had `PSTORE_RAM=m` with no memory region, no console/pmsg zone and no hung-task or soft-lockup panic; a hang or a hard cut left no kernel evidence. The DSGW-210 already had a ramoops region and a built-in driver but also no hang panic, and nothing that kept the record beyond `systemd-pstore`'s 84 MiB overlay partition.
- **After, iHost (RV1126, 32-bit):** patch `0006-rv1126-ihost-ramoops` reserves **1 MiB at 0x30000000** (768 MiB, low memory; same address on the 4 GiB and the 2 GiB variant): 256 KiB console ring, 64 KiB `/dev/pmsg0`, 5 x 128 KiB panic/oops records, ECC 16 B, no ftrace zone. `PSTORE_RAM=y`, `PSTORE_CONSOLE=y`, `PSTORE_PMSG=y` built in, so the driver registers before user space. The build-test reference dtsi follows.
- **Both boards, kernel:** `DETECT_HUNG_TASK` with panic after **240 s** (twice the kernel default: a slow card must not reboot a box; a dead one is unusable long before), `SOFTLOCKUP_DETECTOR` with panic (20 s in kernel mode without scheduling; with `PREEMPT=y` that is a real lockup, not load), `PANIC_TIMEOUT=5` stated explicitly. **Not set, on purpose:** `PANIC_ON_OOPS` (an oops in one driver thread must not reboot a heating controller; pstore records oopses anyway), the hard-lockup detector, RCU-stall panic, watchdog pretimeout panic on the iHost (needs its own device proof; the DSGW-210 has it). All values resolved with the real Kconfig of 6.12 (arm) and 6.18 (arm64): every symbol survives `olddefconfig`.
- **Collector (shared overlay):** `ga-pstore-collect.service` runs after `ga-boot-check` (whose failure trail reads the live records first). A panic/oops record: archive to `/mnt/data/pstore/<utc>-<bootid8>/`, empty pstore, `<4>` journal line naming the panic message, `/run/ga-pstore.json`, verdict file `/share/.ga_last_pstore` for ga_manager. An unclean boot without a panic record (power cut, hard hang, hardware watchdog): console + pmsg archived, `<4>` line. A clean boot: drained silently (the console record exists on every boot; archiving it would wear the eMMC). A record is removed only after a size-verified copy; a failed copy, a full or read-only data partition leaves it in pstore and logs `<3>`. 10 archives kept. `usr/lib/systemd/pstore.conf.d/10-ga.conf` (`Storage=none`, `Unlink=no`) stops `systemd-pstore` from deleting the records before the data partition is mounted.
- **Behaviour change for the journal-trail work:** `systemd-pstore` no longer fills `/var/lib/systemd/pstore`; the archive is `/mnt/data/pstore/*/`. `ga-journal-dump` reads the files of the current boot first (it runs before the collector), but its "archived" source needs `GA_JD_PSTORE_ARCHIVE=/mnt/data/pstore` (one level of sub-directories is already globbed). Not changed here.
- **Not done here:** ga_manager reading `.ga_last_pstore` and putting it into fm health (the warning line already reaches Loki through the tier-0 PRIORITY 0-4 filter); the iHost watchdog pretimeout panic; DSGW-210 region unchanged (no pmsg zone).
- **Proof:** gate `tests/gates/pstore_ramoops/selftest.sh` (23 must-fail + 6 must-pass fixtures, live DT of both boards, live kernel config chain, live collector in 9 behaviour cases, 5 mutants each caught by its own case; CI step in lint.yml). On-device: read-only suite `pstore_device` (PSD-01..07), host-side `crash_panic` extended with CRASH-04d..g and now refuses without `GA_TEST_PANIC_BENCH=1`. Measured on K7 (BOSv1.6 iHost, 4 GiB) 2026-12-02 with a runtime DT overlay: a `sysrq-c` panic record at 0x30000000 survived the reboot through SPL/U-Boot and was read back. Not yet proven on an image: built-in registration, pmsg, console zone, the collector unit, the hang panics (need a dev/rc bake).

## Unreleased (BOSv1.6.3): volatile journal + host/kernel trail (Odoo #2230, option c1)

- **Back to `Storage=volatile`, with a bounded persistent trail.** BOSv1.6.2's persistent journal (PR #1218) costs about +6 MB/h of SD writes (ftrace, flusher writeback) and 79 % of what it stores is container chatter whose priority is meaningless (the Docker journald driver maps stderr to priority 3, the Supervisor logs INFO to stderr). This reverts #1218 (journald config, fluent-bit cursor DB back to `/run`, gate, tests) and adds `ga-journal-trail`: every 2 min (`ga-journal-trail.timer`, `LogLevelMax=notice`, no `Persistent=`) it appends HOST entries without `CONTAINER_NAME` at priority <= warning and KERNEL entries at priority <= warning or matching the keyword set of `ga-journal-dump` to `/mnt/data/journal-trail/trail.log` (2 x 512 KiB hard cap, at most 64 KiB per flush, start and end of a storm kept, fail-closed and loud below 20 MiB free). fsync only when something was appended; the cursor lives in `/run` and advances only after a successful append. One heartbeat line per flush (uptime, load, MemAvailable, ext4 error count, default uplink) is the last line and is replaced in place, so it bounds a hang to "last seen alive at T" without filling the file. Read: `cat /mnt/data/journal-trail/trail.log.1 /mnt/data/journal-trail/trail.log`.
- **Host events the trail needs are emitted at warning by their owners:** the clean boot verdict in `ga-boot-check` (`<4>BOOT VERDICT: clean ...`; the unclean verdict was already `<4>`), the RAUC install reboot in `ga-rauc-install` (`<4>... REBOOT REASON ...`), and the pending reboot/poweroff job, which `ga-journal-dump-shutdown.service` now records through a last `ga-journal-trail shutdown` flush. The uplink switch (`ga-uplink-ladder`: `SWITCH`, `switched`) already logs at warning; a gate now pins it.
- **Upgrade from BOSv1.6.2:** `ga-journal-trail-migrate.service` (once per boot, silent when there is nothing to do) salvages the host/kernel warnings of the old persistent journal in `/var/log/journal` (= `/mnt/data/logs`) into the trail, then deletes the old journal files and the old fluent-bit cursor DB. A failed salvage keeps the files once and discards them on the second boot; journald holding files open there (Storage= flipped back) or files that cannot be deleted are reported at warning level. It never fails the boot.
- **Tests.** Host gate `tests/gates/journal_trail` (20 must-fail fixtures, a must-pass tree, the live scripts over a fake journal, mutants that must each break their own assertion, migration cases); build tests JD-B08..B11 (and the frozen board fixtures refreshed); on-device suite `journal_trail_device`; `jq_regex` pins the one new jq program.

## BOSv1.6.0-dev11 (DSGW-210 dev, feat/1.6-haos18)

dev10 plus ga-bootstrap 1.2.17 (Odoo #2132, #2066), the F5 updater.json seed (Odoo #2065), ga_manager 0.277.6 (the DSGW pin moves from 0.277.3, the 1.6.0 final freeze hold removed; the store serves 0.277.6) and the storage watchdog (reboot step off). Marker only: `gaos_release_dsgw210`.

## BOSv1.6.1-rc3 (iHost, feat/1.6-haos18)

**Re-bake pins (2026-11-23).** The first rc3 bake (ga-ops run 45149580691) was blocked by the CVE gate (10 fixable CRITICAL in 3 images) and the drift gate. It now pins:
- **Core 2026.10.4.6:** 2026.10.4.5 rebuilt FROM the base pinned at apt20261123. It fixes mariadb CVE-2026-44172 and CVE-2026-49261, and is the first use of the WP-D base-pin emergency path (ga-core-armv7 #17; runs 45152219770 and 45159954488).
- **ga_influxdbv1 0.0.25:** 0.0.24 slim, i.e. Chronograf and Kapacitor removed (Odoo #1973, ADR-0044 Amendment 2026-11-12), plus the nginx CVE-2026-113425/121810/123007/123633 rebuild. It is in rc3 by Manager decision; the rc3 K31 fresh-flash gate checks influx. The field store stays DRAFT until that gate is green (`store_ahead` declared).
- **ga_hmvapp_addon stays at 2.6.3**, with a hold until 2026-12-18: 2.6.4 is published but unproven (Nuitka/runtime-module checks pending).
- **mosquitto 7.2.7:** a security rebuild of 7.2.6 with no source change (MQTT #19). It fixes nginx CVE-2026-113425/121810/123007/123633 and updates krb5 to deb13u2 and Go to 1.27.3. `store_ahead` is declared.

rc2 plus: Core 2026.10.4.5 + ga_influxdbv1 0.0.23 (CVE-2026-99306, #1125); ga_manager 0.277.11 (#1114); OTA falls back to the prod slot only on a 404 (#1132, Odoo #2136); os-release symlink fix (#1118); USB allowlist keyed on controller:chain (#1122, DSGW only, no iHost effect); the storage watchdog reboot step is now ON by default.

### Storage watchdog: reboot step default ON (Odoo #2098)

- `GA_STORAGE_WD_REBOOT=1` in the baked `/etc/ga-services.conf` (was 0). Decision after K31 storage-watchdog soak #2 (PASS, Odoo #2098). A device can still opt out with `GA_STORAGE_WD_REBOOT=0` in `/mnt/data/ga-services.conf` (read once at service start). The script's own fallback when no conf is readable stays 0 (detection only, logged loud): an unreadable config must never arm a reboot.
- Proof: `tests/ga_tests/storage_watchdog/selftest.sh` SWD-22 now asserts exactly one `GA_STORAGE_WD_REBOOT=1` assignment in the baked conf; red against the previous conf (20/21, SWD-22 FAIL), green after.

### Release gate: both vccio5 paths are required evidence for iHost releases >= BOSv1.6.1 (Odoo #1981)

- iHost image default VCCIO5 3v3 (option B); OTA keeps the running mode. `create-release.sh --release` now also refuses unless the evidence file carries `vccio5_fresh_sd=PASS <pointer>` (a fresh SD flash without the key booted 3.3 V, read on the device) and `vccio5_ota_keeps_1v8=PASS <pointer>` (a device on BOSv1.6.0 at 1.8 V, OTA'd to the release, still runs 1.8 V after the reboot). A missing, duplicated, empty, non-PASS or pointer-less value is refused and names the field. Not required for non-iHost images or releases below 1.6.1. Field list: `GA_GATE_VCCIO5_FIELDS` in `scripts/lib/release-gate.sh`.
- Proof: `tests/gates/release_evidence/selftest.sh` 55/55; it reads the LIVE field list, mutates each key six ways (each refusal must name that key), and has seven new must-fail fixtures; red against the previous gate code (7 fixtures pass through, the live-list section aborts), mutation checks (key dropped from the list, bare PASS accepted) each caught.

### Tests: on-device suites for every rc3 feature (standing rule 2026-11-17)

- Seven new device suites in the `device` lane (`run_all.sh`): `ga_manager_guard_device` (#2166), `ga_manager_stop` (#2165), `uplink_device` (#2112; `BENCH.md` for the dongle scenarios), `ota_identity_device` (#2160, dry run), `resident_info_device` (#2144, #2145), `baked_boot_device` (#2065, #2067 device side), `storage_watchdog_device` (#2098). Destructive steps sit behind `GA_TEST_DESTRUCTIVE=1`; `run_device_tests.sh --ssh` forwards that and `GA_TEST_FRESH_BOOT` / `GA_TEST_MINT_TOKEN` when set to 1. Host-side selftests (dash + busybox) run in CI `host-suites`.

### Security: linux-libc-dev 6.12.117-1 in Core and ga_influxdbv1 (CVE-2026-99306)

- **CVE-2026-99306** (Linux kernel ceph mdsmap bound check, CRITICAL, fixable) in the Debian package `linux-libc-dev` 6.12.115-2 -> 6.12.117-1 blocked the container CVE gate on `home-assistant-aarch64:2026.10.4.4` and `ga_influxdbv1-aarch64:0.0.22` (DSGW bake BOSv1.6.0-dev16). armv7 carries the same package (Core 2026.10.4.4 base layer, ga_influxdbv1-armv7:0.0.22); no behaviour change.
- **Core 2026.10.4.4 -> 2026.10.4.5** (ga-core-armv7 `APT_REFRESH` bump, FFmpeg layers cached; both arches; the toolchain stays in the Core image, see `.runtime-toolchain-gate`). **ga_influxdbv1 0.0.22 -> 0.0.23** (influxDBv1 #38: luarocks and the kernel headers only it pulled in are removed from the image). Pins in `version.yaml`, `buildroot-dsgw210/external.mk`, both `addon-images.json`, `expected.env`; the Core channel pin moves in haos-version (paired PR). ga_influxdbv1 0.0.23 pairs with the vibe_addons store PR (lockstep).

### Security: Go module floors (x/net 0.62.0, compress, otel, go-jose) and expat 2.10.0 (Odoo #2162)

- **Go module floors raised** in `buildroot-external/go-modfloor.mk` (applies to netbird, telegraf, os-agent, runc, containerd, docker-engine, docker-cli): golang.org/x/net v0.60.0 -> v0.62.0 (CVE-2026-78661), x/crypto v0.57.0 -> v0.58.0 and x/text v0.42.0 -> v0.43.0 (x/net 0.62.0 requires them), and new floors github.com/klauspost/compress v1.18.7 (CVE-2026-63209), go.opentelemetry.io/otel v1.41.0 (CVE-2026-29181), github.com/go-jose/go-jose/v4 v4.1.6 (CVE-2026-116587). `go-modfloor.sum` pins the 26 new go.sum lines (discovered against sum.golang.org, then proven complete by running the hook in its real GOSUMDB=off mode on all seven source trees).
- **expat 2.9.0 -> 2.10.0** (target and host) through `container-floor.mk` (CVE-2026-113351, -115506, -117610, -118370); hash file `buildroot-external/patches/expat/expat.hash`, tarball checked against the maintainer's detached signature. SONAME stays libexpat.so.1.
- Gates: `GOTC-IN-07` minimums raised/extended, `check-container-floor.sh` inspects 4 packages, new modfloor must-flag fixtures and a seam fixture at the live floors, board-matrix `go-version-m.txt` fixtures lifted to the hook-derived versions (a real bake must re-capture them).
- **NetBird is rebuilt** with the bumped x/net/x/crypto/x/text/x/sys: mesh connectivity is proven on the rc3 K31 fresh-flash gate (mesh up + SSH login), not by this change. gRPC is not bumped.

## BOSv1.6.1-rc2 (iHost, feat/1.6-haos18)

rc1 plus everything merged on the line since (`git log 67cd2551e..HEAD`) and the component bumps:
- F1, baked images unpacked at build time so a fresh device installs add-ons without a GHCR download: report-mode gate check-baked-snapshots.sh (#1086), `docker load --platform` unpack, patch 0135 (#1088), the current dind script (patch 0136), updater.json no longer written behind a pipe (patch 0137), VER-13 enforcing and the VER-14 gate (#1093, Odoo #2067, #2065).
- F5, the baked updater.json seeds every plugin, Supervisor and Core version + image (#1084, Odoo #2065).
- ga-bootstrap 1.2.17: `ha addons info` parsed from stdout only, no 180 s dead gap (#1085, Odoo #2066, #2132).
- Supervisor 2026.10.5.4 (F3 = ha-supervisor #54: PULL_STALL_TIMEOUT 90 -> 300 s so a silent on-device unpack does not fail the install; Odoo #2065). Image on GHCR for armv7 and aarch64; the pin lives in haos-version line/1.6/rc.json and version.yaml.
- Resident UI, Einstellungen: Zigbee device list (Odoo #2144), software version tile (Odoo #2145), no search/Assist (Odoo #2146): ga-frontend-bundle 1.23.11 + greenautarky_site 2.13.0.
- greenautarky_site 2.13.0 carries the onboarding fix #87: the PIN file is read off the event loop in /verify_pin (Odoo #1744).
- ga_manager 0.277.6: status.json carries ga_release and a changed version rewrites it at once (Odoo #2145). Store (vibe_addons #348) and both boards' pins in lockstep.
- Build container: zstd decoder so the runtime toolchain gate can read zstd image layers (#1090, Odoo #1975).
- NOT in rc2: Odoo #2112 (iHost stays on a GA dongle Wi-Fi without data service, no fallback) and Odoo #2120 (ota-update pre_backup:true makes no backup via rauc_install_via_host_service). No merged fix exists for either; take a backup explicitly before every OTA.

## BOSv1.6.1-rc1 (iHost, feat/1.6-haos18)

First release candidate of BOSv1.6.1. Everything merged on the line since the BOSv1.6.0 tag (40355e42), from `git log 40355e42..d1013303`:
- VCCIO5 option B: a new device boots 3.3 V from the image alone, the OTA hook pins the running mode first (#1071, Odoo #1981).
- Toolchain gate: the bake reports a build toolchain in any baked container, report mode on the 1.6 line (#1069, Odoo #1975).
- ga_manager 0.277.5 on the 1.6 line, met dedupe (#1078, #1081, Odoo #2059).
- runc takes the Go module floors, GOTC-05 exemption removed (#1079, Odoo #1270).
- ga-enroll exits 1 on an incomplete enrolment so Restart=on-failure retries (#1080, Odoo #2005).
- ga-storage-watchdog, reboot step behind GA_STORAGE_WD_REBOOT, default off (#1082, Odoo #2098).
- DSGW-210 only (no iHost effect): Core pin 2026.10.4.3-dev -> 2026.10.4.4, a -dev Core tag is refused everywhere (#1075, Odoo #1985).

## Unreleased (BOSv1.6.1, feat/1.6-haos18): ga-manager-guard - a dead ga_manager is revived from the host (Odoo #2166)

The Supervisor watchdog revives a crashed ga_manager only while its per-install watchdog toggle is ON (default OFF; ga_manager sets it on its own start, so a device where it never ran, a Supervisor state reset or a reinstall has it off) and only until it gives up after 5 failed restarts; nothing on the host restarted it after that. `ga-manager-guard` (timer +3 min, then every 2 min) closes both gaps independent of ga_manager: (A) every tick it reads `ha addons info 99f1cad4_ga_manager` and turns the watchdog toggle ON when it is not, by a Supervisor API POST from inside hassio_cli with its own token (the `ha` CLI has no `addons options` subcommand, measured on K31) and ASSERTS it by reading `.data.watchdog` back (WARNING; ERROR if it is still off); (B) a ga_manager that has not been `started` for >= 600 s of monotonic time is started via `ha addons start`, verified, and after 3 consecutive failed starts it logs ERROR on every tick and publishes `start_failing` in `/share/ga-manager-guard.json`. A deliberate stop is respected through the marker `/mnt/data/.ga-manager-deliberate-stop` (expires after 24 h so a forgotten marker cannot switch the net off for ever); an operator `ha addons stop` WITHOUT the marker is restarted after the 10 min grace. Not installed yet (fresh flash) or Supervisor unreachable: no-op. No reboot step: a reboot of the whole device for a dead add-on is not argued safe here (see the PR). Proof: host suite `ga_manager_guard` (25 checks, 5 mutants red, dash and busybox). The API call from hassio_cli (token env, curl or busybox wget) is stub-tested only; not run on a device.

## Unreleased (BOSv1.6.1, feat/1.6-haos18): baked container images unpacked at build time (Odoo #2067, #2065)

- Patch 0135 (#1088): `docker load --platform` per board arch, so the containerd snapshot store is filled in the image and a fresh device no longer unpacks Core (about 9 min on the iHost) and every add-on on first boot. data.ext4 about 2x larger (3471 -> 7140 MiB measured on the rc13 images), image about 8.2 GB.
- CORRECTION of the #1088 text ("VER-13, enforcing"): VER-13 was in REPORT mode, so the DSGW dev11 bake (tree 3d28fae6, 0135 applied) went green with 0 snapshots. Cause: the bake ran a stale copy of dind-import-containers.sh from the incremental build dir (Buildroot rsyncs it once; update mode never refreshed it). F1 was NOT effective in dev11.
- Patch 0136: create-data-partition.sh installs the current dind-import-containers.sh into the build dir on every bake (SRC-DIND-01).
- VER-13 now ENFORCES by default (GA_SNAPSHOT_GATE_MODE=report is the explicit opt-out); fixture proof 0 snapshots -> rc 1.
- Patch 0137: a failing gen-updater-json.sh stops the bake (it was piped into tee without pipefail and could leave a 0-byte updater.json). New gate VER-14 / scripts/check-baked-updater.sh compares the BUILT updater.json in data.ext4 with version.json (the source grep SRC-06 passed on rc1 while the seed was Core-only).

## Unreleased (BOSv1.6.1, feat/1.6-haos18): ga-storage-watchdog — reboot when the data partition dies (Odoo #2098; reboot step OFF by default)

K186 2026-11-12: the SD / data partition died and nothing fired for days (HW watchdog petted from RAM by PID 1, docker FailureAction only on dockerd exit, mesh healthy, Supervisor watchdog never reboots the host).
- New `ga-storage-watchdog.service` (Type=notify, WatchdogSec=120, FailureAction=reboot-force, enabled via `multi-user.target.wants`) + `/usr/sbin/ga-storage-watchdog`. Probes every 30 s: O_DIRECT read of `/mnt/data/.ga-storage-wd-probe`; every 20th tick (10 min) write + fsync + O_DIRECT read-back of a random nonce (SD wear). EIO, a hang (> 10 s) or a differing read-back = failure.
- No persistent reboot counter (it would live on the dead medium): the watchdog ARMS only after 3 consecutive good probes after boot. Until then it pings unconditionally, so a dead medium (device never gets far) or a flaky one never makes a reboot loop; a reboot needs a fresh failure after proven health. READY is sent at start, never waits for the disk.
- Detection + report are always on: journal (`<3>` STORAGE DEAD, `<4>` ARMED / RECOVERED, shipped by tier-0), `/dev/kmsg` (and `/dev/pmsg0` when present) and a RAM status file `/run/ga-storage-watchdog.json` (state armed/unarmed/failing, consecutive_ok/fail, reason) for ga_manager / fleet-manager (#2100).
- The reboot step is behind `GA_STORAGE_WD_REBOOT` (ga-services.conf, default 0; override in `/mnt/data/ga-services.conf`, read once at start). With 0 the failing probe is reported and the ping continues; the script exits 0 on every path (flag off / not armed), so the unit's static FailureAction cannot fire from a script crash. Default ON for new devices only after a K31 72 h soak (separate step).
- pstore/ramoops on the iHost (RV1126, `buildroot-ihost`): NOT available at the time of this entry (superseded by the BOSv1.6.3 entry above, Odoo #2101). `CONFIG_PSTORE_RAM=m` (+PSTORE_BLK=m) only; no PSTORE_CONSOLE/PMSG/DEVICE_DRIVER, and `rv1126-sonoff-ihost.dts` has no `reserved-memory` `ramoops` node (the DSGW-210 has both). Needed for a disk-less reason trail: `CONFIG_PSTORE_RAM=y`, `CONFIG_PSTORE_PMSG=y` (+`PSTORE_CONSOLE=y`), a `ramoops` reserved-memory node in the iHost DTS (not touched by U-Boot/boot ROM across a warm reset: to be measured), and `systemd-pstore`. Until then the reason goes to the kernel ring buffer (`/dev/kmsg`; shipped by tier-0 only while the network and journal survive) and the status file.
- Proof: `tests/ga_tests/storage_watchdog/selftest.sh` 21/21 on the LIVE script with stub dd / systemd-notify / sleep (fault injection per tick: EIO, hang, slow, corrupt read-back, vanished file): healthy disk pings every tick; failures after arming withhold the ping only with the flag ON; never-armed and flag-OFF paths keep pinging; static unit checks. No QEMU / dm-flakey harness exists in this repo: the dm-error proof that THIS service reboots a real device is the K31 canary step.

## Unreleased (BOSv1.6.1, feat/1.6-haos18): iHost vccio5 option B — the image boots 3.3 V without a key; an OTA pins the running mode first (Odoo #1981)

Decision Thomas 2026-11-12 (option B): a NEW device boots vccio5 = 3.3 V from the image alone, the field keeps 1.8 V. Implementation detail by the Manager the same day: the OTA hook pins the RUNNING mode, not "always 1v8" — a keyless new device would otherwise drop to 1.8 V at its first update.
- `boot.scr` (`uboot-boot.ush`): no `ga_vccio5` key (or an empty value) and `ga_vccio5=3v3` load the 3.3 V variant; `ga_vccio5=1v8` and any other value load the 1.8 V DTB (an unexpected value never puts a used unit on 3.3 V, and says so). A missing variant still falls back to 1.8 V, loudly. `ga.vccio5=<loaded>` stays on the kernel command line.
- RAUC bundle hook (`patches-haos/0113`, upstream `ota/rauc-hook`): in `install-check` — which RAUC runs from the NEW bundle before any slot is written, on every install path (rauc v1.13 source: CLI and Supervisor `InstallBundle` both end in `install_run` → `do_install_bundle`: pre-install handler → install-check → slot installs) — a device WITHOUT a key gets its running mode written as one: `ga.vccio5=3v3` on `/proc/cmdline` → `ga_vccio5=3v3`; `1v8` or no argument (pre-#1900 boot.scr, i.e. 1.5.x and 1.6 up to rc14) → `ga_vccio5=1v8`. Cross-checked against PMUGRF 0x140 bit 5; a mismatch, an unreadable register or a key that does not read back aborts the install with exit 11 — RAUC reports a hook's reason only for exit >= 10, and only its LAST stderr line (measured with a real RAUC 1.13). "Key" is read as boot.scr reads it: the LAST `ga_vccio5=` line counts (line-anchored — a commented line is no key), an empty last value is no key; when pinning, every `ga_vccio5=` line is replaced by exactly one. A key `1v8` (or any other value) is left alone; a key `3v3` on a unit that RUNS 1.8 V (hand-written key, pre-#1900 card) is refused with exit 11 — this boot.scr would otherwise move it to 3.3 V. Only for compatible `haos-ihost`.
- Not affected: the second-slot mirror (#1058, open) writes kernel + rootfs with `rauc write-slot` only — no hook, no `/mnt/boot`, so neither `boot.scr` nor `haos-config.txt` changes.
- Rollback: `/mnt/boot` is shared by both slots (#1520). A fallback to an older slot boots THIS boot.scr too, and stays on 1.8 V only because the key was pinned before the install — not because an older boot.scr would ignore it.
- `hw_iodomain` `iod_mode` mirrors the new rule (no key / empty / 3v3 = 3v3; 1v8 / anything else = 1v8).
- Measured on bench units 2026-11-12: two on BOSv1.5.3 and one on BOSv1.6.0-rc2 — debugfs regmap readable, 0x140 = 0xa6, no `ga.vccio5` on cmdline, no key (the hook pins 1v8 there); a fresh unit on rc13 with 3v3 — `ga.vccio5=3v3`, 0x140 = 0x86. `rauc.service` has no sandboxing (MountFlags=slave), so the hook sees the host's debugfs and /mnt/boot.
- Proof: `tests/gates/vccio5_rauc_hook/selftest.sh` 39/39 on the LIVE patched hook (the six spec cases, 3v3 key on a 1.8 V unit, last-line / empty-last-value, commented key, empty key, CRLF, no trailing newline, missing file, read-only /mnt/boot, mv that fails / that moves nothing (read-back), foreign board, upstream compatible check) incl. 13 mutations, each caught by its specific case (incl. the kernel-argument anchor: a `foo.ga.vccio5=` token is not `ga.vccio5`); `rauc_e2e.sh` through a real `rauc service` 6/6 (refusal: slot untouched, reason shown; accepted: slot + key written); red before the exit-11 fix (reason swallowed). `ihost_vccio5_bootscr` 11/11 (4 new mutations), `hw_iodomain` selftest 80/80.
- Build gate BLD-VCC-02 (iHost): the produced bundle's manifest declares `install-check` and the hook file it names calls `ga_vccio5_pin` — read from the bundle (unsquashfs), not assumed from the source. Board-matrix fixtures ship the LIVE patched hook in the synthetic bundle; red proofs: manifest without `[hooks]`, upstream (unpatched) hook, the call commented out (the check requires the uncommented call inside the `install-check` branch).
- Known behaviour (by design, tracked): a used unit whose `haos-config.txt` loses the `ga_vccio5` line boots 3.3 V at the next boot — every write path that touches the file must keep the key; a `ga_vccio5=3v3` key on a unit that nevertheless runs 1.8 V is refused at every OTA until the key is corrected to `1v8`; card writes (flasher, SD) do not pass through the OTA pin — a used unit is re-flashed with an explicit `1v8`.
- MUST land together: the boot.scr fallback without the hook would put keyless field units on 3.3 V at their next OTA. Follow-up #1984: station `verify()` and `ga-provision.sh` (#1978) accept a keyless card that loaded 3v3.

## BOSv1.6.0 (iHost FINAL, feat/1.6-haos18)

BOSv1.6.0 is exactly the tree of BOSv1.6.0-rc14 (commit abb36e1); only the release marker differs (`gaos_release`, `EXPECTED_GA_RELEASE`). Content = rc14 (see the next section): Supervisor 2026.10.5.3, Core 2026.10.4.4, HAOS 18.4, store sync (ga_zigbee2mqtt 2.12.1-12, ga_manager 0.277.3, ga_default_addon 2.3.1), ga-frontend-bundle 1.23.10, ga-heating 0.14.4. K31 fresh-flash gate on rc14: green with caveat (Odoo #1935).

Known issues: #1962 first converge on fresh flash fails, self-heals via pairing / identity-backfill; fix in 1.6.1.

### Release set (N62)

Versions read from the tree (`version.yaml`, `buildroot-external/package/hassio/addon-images.json`, `buildroot-ihost/configs/ga_ihost_full_defconfig`, `tests/ga_tests/os_integrity/expected.env`) at BOSv1.6.0 = rc14 tree. "no changelog" = none exists / none linked.

| Artifact | Version | Changelog / release |
|---|---|---|
| HAOS base (image `bos_ihost-18.4.1.6_prod_*`) | 18.4 (HAOS fork; `haos` submodule @ 4a7dab4) | no changelog (upstream: https://github.com/home-assistant/operating-system/releases) |
| Linux kernel (`ga_ihost_full_defconfig`) | 6.12.115 | no changelog |
| OpenSSL (pinned buildroot, `expected.env`) | 3.5.9 | no changelog |
| Supervisor (GA fork) | 2026.10.5.3 | no changelog |
| Home Assistant Core (GA build) | 2026.10.4.4 | no changelog |
| Plugins dns / cli / audio / observer / multicast (`expected.env`) | 2026.09.1 / 2025.10.2 / 2025.08.1 / 2025.02.1 / 2025.08.1 | no changelog |
| Add-on ga_manager | 0.277.3 | https://github.com/greenautarky/vibe_addons/blob/main/ga_manager/CHANGELOG.md |
| Add-on ga_zigbee2mqtt | 2.12.1-12 | no changelog |
| Add-on ga_default_addon | 2.3.1 | https://github.com/greenautarky/vibe_addons/blob/main/ga_default_addon/CHANGELOG.md |
| Add-on ga_hmvapp_addon | 2.6.3 | https://github.com/greenautarky/vibe_addons/blob/main/ga_hmvapp_addon/CHANGELOG.md |
| Add-on mosquitto (ga_mosquitto) | 7.2.6 | https://github.com/greenautarky/vibe_addons/blob/main/mosquitto/CHANGELOG.md |
| Add-on ga_influxdbv1 | 0.0.22 | no changelog |
| Add-on ga_ihosthardwarecontrol | 1.2.2 | no changelog |
| Add-on sonoff_dongle_flasher (ga_dongle_flasher) | 1.3.8 | https://github.com/greenautarky/vibe_addons/blob/main/hassio-ihost-sonoff-dongle-flasher/CHANGELOG.md |
| ga-frontend-bundle | 1.23.10 | https://github.com/greenautarky/ga-frontend-bundle/blob/main/CHANGELOG.md |
| ga-heating | 0.14.4 | https://github.com/greenautarky/ga-heating/blob/main/CHANGELOG.md |
| greenautarky-site (HA integration) | 2.12.13 | no changelog |
| greenautarky-telemetry | 0.2.4 | https://github.com/greenautarky/greenautarky-telemetry/blob/main/CHANGELOG.md |
| ga-bootstrap (rootfs overlay) | 1.2.17 | https://github.com/greenautarky/ga-bootstrap/blob/main/CHANGELOG.md |
| ga-telemetry-config (rootfs overlay) | 1.1.1 | https://github.com/greenautarky/ga-telemetry-config/blob/main/CHANGELOG.md |


## Unreleased (feat/1.6-haos18): hw_iodomain IOD-07 reads the whole boot, not a flooded ring buffer (Odoo #1961)

- IOD-07 ("no io-domain error strings") read `dmesg` AFTER IOD-06, and IOD-06's read of debugfs `pinconf-pins` writes one `unsupported pinctrl` kernel line per pin (4,349 on an iHost on BOSv1.6.0-rc13, 2026-11-12). The ring buffer then started at the moment the suite ran; boot-time io-domain errors could no longer be seen and IOD-07 stayed green — blind to the very error it exists for. (The PASS on that unit was still correct: the full kernel journal had 0 io-domain errors.)
- Now: the kernel log is captured BEFORE IOD-06, from `journalctl -k -b 0` (the whole boot; `dmesg` only without a journal), and IOD-07 FAILS when the capture does not reach back to the boot (no `Booting Linux` line) instead of passing a rotated buffer as clean.
- Known limit: the suite is meant for after a fresh boot. With a long uptime and a volatile journal, vacuuming can drop the `Booting Linux` line; IOD-07 then FAILS loudly (fail-closed, not a false green) — reboot, then run it.
- Selftest 78 checks (ISO-70..75 new, ISO-31 now asserts the reason). Red: the old library fails ISO-70/73/74; coverage check removed → ISO-70/74; journal preference removed → ISO-73; capture removed from before IOD-06 → ISO-75. Live on the device (rotated dmesg): journal → IOD-07 PASS; journal unavailable → IOD-07 FAIL with the coverage message (the old suite passed there).

## Unreleased (feat/1.6-haos18): BOSv1.6.0-rc14 pins (iHost) and BOSv1.6.0-dev10 (DSGW210)

rc14 = rc13 plus:

- Add-ons, store-lockstep (pins equal vibe_addons main; the rc13 drift holds for z2m and gm are removed): ga_zigbee2mqtt 2.12.1-11 -> 2.12.1-12 (store #342, TS0014 countdown converter), ga_manager 0.277.1 -> 0.277.3 (store #343), ga_default_addon 2.1.7 -> 2.3.1 (store #345). All other add-on pins re-checked against the store: unchanged and equal.
- ga-frontend-bundle 1.23.9 -> 1.23.10 and ga-heating 0.14.2 -> 0.14.4 (OCI digest sha256:93cd2fc9d0c482cccd3661daaf36580ad0bffbd8eb1ebe85f75384ba94f2ee51). greenautarky-site stays 2.12.13 (no post-#87 tag approved).
- Already on the line since rc13, no pin needed: #1065 (release evidence filed after generate_sbom), #1063 (verify-sd.sh --flash requires --vccio5), #1068 (hw_iodomain IOD-07 reads the whole boot).
- Not included: #1058 (second RAUC slot), pending, decision at the freeze (depends on a device proof).

## Unreleased (feat/1.6-haos18): BOSv1.6.0-rc13 pins (iHost) and BOSv1.6.0-dev9 (DSGW210)

rc13 = rc12 plus:

- greenautarky-site 2.12.9 -> 2.12.13: the K188 admin-bypass fix (2.12.12) and the login-flow hardening (2.12.13, session-bound PIN). Tag v2.12.13 exists and its Release workflow succeeded (2026-11-11).
- Already on the line since rc12, no pin needed: #1046 (stager fix), #1047 (iHost vccio5 = 3.3 V DTB, `ga_vccio5=3v3`, fresh flash only), #1056 (firewall fail-open is loud, with failure-injection tests).
- Add-on drift holds (until 2026-11-25), so the bake `images-per-arch` drift leg stays green: ga_zigbee2mqtt (2.12.1-12 published, store PR vibe_addons#342 pending) and ga_manager (0.277.2/0.277.3 published or building, store PR vibe_addons#341 pending). Pins stay at the store values 2.12.1-11 and 0.277.1; both move with the store sync in rc14.

## Unreleased (feat/1.6-haos18): iHost vccio5 = 3.3 V for freshly flashed devices, 1.8 V kept everywhere else (Odoo #1900, #1484)

The iHost Ethernet RMII/MDIO bank VCCIO5 is physically 3.3 V: the RTL8201F PHY runs its IO from DVDD33, and the PHY reset pin measured 3.3 V on two units (2026-11-11). GA images declared it 1.8 V since `3c8c6f49d` (2026-03-11; its premise "VCCIO5 = SDIO" was wrong, SDIO is VCCIO3). A unit that ran the 1.8 V setting lost its PHY in the correct 3.3 V setting, under stock and under GA; a factory-fresh unit works at 3.3 V with this kernel. Decision 2026-11-11: only freshly flashed devices move to 3.3 V.

- The image now carries `rv1126-`/`rv1109-sonoff-ihost-vccio5-3v3.dtb` next to the unchanged 1.8 V DTBs. `make-vccio5-3v3-dtb.sh` derives them at image build (host-dtc added to the defconfig) and fails the build unless exactly `vccio5-supply` changed from `vcc_1v8` to `vcc_3v3`.
- `uboot-boot.ush` loads the variant only when `haos-config.txt` carries `ga_vccio5=3v3` (the flasher writes it on a fresh flash). `haos-config.txt` is device-owned and restored by the RAUC boot hook, so an OTA never changes a device's setting. A requested but missing variant falls back loudly on the console. The loaded variant goes to the kernel as `ga.vccio5=<3v3|1v8>`.
- `hw_iodomain` judges each device against the pinned set of its mode (`1v8`: 0x140 = 0xA6, vccio5 → vcc_1v8; `3v3`: 0x86, vcc_3v3; real captures from the iHost-A bench unit in both modes). The new `IOD-00` fails a silent fallback. `IOD-06` now expects MDC pin 82 = 2 mA in both modes: the old 4 mA came from a modelled fixture and could not pass on a real unit. Selftest 69/69. Booted on iHost-A through U-Boot: 3v3 key → 3v3 DTB / 0x86, key without the variant → loud 1v8 fallback (IOD-00 red), no key → 1v8. New build check `BLD-VCC-01` asserts both variants on the real boot artifact.
- Gate `tests/gates/ihost_vccio5_bootscr` evaluates the LIVE `boot.scr` block (review finding: no gate covered it). The `test -e` guard must protect `setenv fdtfile`, and a missing variant must fall back to 1v8. It also covers the rv1109 path and the `ga.vccio5=` prefix. Six mutations go red, and a script without the block fails the extraction. `hw_iodomain`'s mode parser now mirrors U-Boot exactly: the last `ga_vccio5=` wins, and the value must be exactly `3v3` (a trailing space or CR means 1v8).
- No fresh flash may come out on 1.8 V (Thomas, 2026-11-11). `scripts/verify-sd.sh --flash` now always marks the card `ga_vccio5=3v3` and FAILS on an image without the 3.3 V DTB ("DO NOT USE this card"); `--allow-pre-1900-image` lets jump tests (norm N61) start from an old release, loudly. Logic in `scripts/lib/vccio5-key.sh`, gate `tests/gates/vccio5_key`. The flasher (ga-flasher-py #132) enforces the same contract.
- **Superseded the same day (Odoo #1944, Thomas 2026-11-11: "Pflichtangabe je Flash"):** units that had run the 1.8 V setting behaved unpredictably at 3.3 V on the bench (2 of 4 lost the PHY), a factory-fresh unit needs 3.3 V — so the setting is chosen on every flash and has NO default. `verify-sd.sh --flash` (and `--all`) now requires `--vccio5 3v3|1v8` and exits before the first `dd` without it; `3v3` still refuses a pre-#1900 image, `1v8` writes an explicit `ga_vccio5=1v8` on any image (jump tests, N61). `--allow-pre-1900-image` is retired. Gate `tests/gates/vccio5_key` (21 checks) drives the live `vcc_mode_verdict`/`vcc_seed_dir` and checks that the refusal precedes the first `dd`; red against #1047 (the library lacks the verdict), with the refusal's `exit` removed, and with an empty mode defaulting to 3v3. The flasher enforces the same contract (ga-flasher-py #134), including the provisioning station. Review delta: a repeated `--vccio5` with a different value is refused; the argument check now runs BEFORE the sudo re-exec (a bad call fails before any password prompt), and the gate drives the live `verify-sd.sh` parser without root (`GA_VERIFY_SD_ARGCHECK_ONLY=1` stops right after the check, a fake `sudo` on PATH turns any call that would reach root into a red case) — 30 checks; the reviewer's mutant `VCCIO5="${VCCIO5:-3v3}"` is red.

## Unreleased (feat/1.6-haos18): the iHost USB serial gadget carries a serial number (Odoo #1723)

The iHost's built-in `g_serial` gadget exposed no `iSerialNumber`, so a flasher station could not identify the device from the USB descriptor. `uboot-boot.ush` now appends `g_serial.iSerialNumber=${serial#}` to `bootargs_ga` (only when `serial#` is non-empty). New device test `HW-08e`, host gate `tests/gates/ihost_gadget_serial`.

## Unreleased (feat/1.6-haos18): OS files find Supervisor's add-on data under apps/ as well as addons/ (Odoo #1610)

Supervisor 2026.10 renamed the host data root `/mnt/data/supervisor/addons/` to `apps/`, and 15 OS files still named the old one. On a BOSv1.6.0-rc6 device that meant device label `unknown`, Loki user `anonymous`, no RAUC slot picture published, and five `.path` units (OS install request, Ethernet override retire, telemetry profile, host release, SSH principal label) watching paths that never appear. `ga-telegraf-env` carried the same defect.

One resolver, `/usr/libexec/ga-data-root.sh`, follows the RUNNING Supervisor: the `io.hass.version` label of `hassio_supervisor` (>= 2026.10 uses `apps/data`, below uses `addons/data`), because a device rolled back from 1.6 to 1.5.x keeps a stale `apps/data` next to the live `addons/data` (Supervisor 2026.10 only renames `addons/data` when `apps/data` does not exist). With Supervisor not running a tree only counts if it holds the `*_ga_manager` dir, the newer one wins, and an undecidable case fails loudly on stderr; it never invents a default. Every consumer asks it (the three iHost-only scripts too). A `.path` unit cannot call a function, so each lists both literal paths and whichever exists triggers the same service, which resolves the root itself. Gate `scripts/check-data-root.py` (`tests/gates/data_root`) fails when any shipped file outside the resolver names the root, a `.path` unit names only one variant, or a spelling is built from variables, split quotes or continued lines (scans the OS overlays, `scripts/` and the workflows).

`ga-addon-prime` retries the per-slug update while Supervisor answers "not ready to perform this operation" (5, 10, 20, then 30 s steps, 600 s in total); every other error is as loud as before. The whole script now runs under ONE 540 s deadline, below the unit's `TimeoutStartSec=10min`, so its loud FAILED line always precedes systemd's kill (a hung docker call is cut by `timeout`).

## Unreleased (feat/1.6-haos18): watchdog for a persistent Supervisor cli-plugin install failure (Odoo #1706)

The Supervisor's plugin install loop retries every 30 s for ever when installing the cli plugin fails (log: "Error on installing cli plugin, retrying"); hassio_cli is never created and nothing that needs it starts. The trigger is any persistent cli-install failure; the case measured on a fresh flash was a first version fetch that raced the network and left "no connectivity" cached, which a Supervisor restart clears (a failure that survives a restart is reported once, not looped). `ga-supervisor-cli-watchdog` (timer +2 min, then every minute) restarts haos-supervisor ONCE per boot when the Supervisor has been up >= 150 s of monotonic time (healthy fresh flash: supervisor unit +47 s, cli +25 s after container start; the gate is 3-6x that and acts before ga-addon-prime gives up waiting for the cli), hassio_cli is not running and the last 500 Supervisor log lines carry that signature. It then makes sure ga-addon-prime runs: a prime that is still waiting is restarted by systemd (Requires=), one that already gave up is restarted once by the watchdog. The age is monotonic and the log check a line count, so an NTP step either way changes nothing. If the per-boot marker on /run cannot be written there is no restart (fail closed). ERROR once per boot for "cli missing without the signature", WARNING afterwards; status in `/share/ga-supervisor-cli-watchdog.json`. The signature is pinned to the Supervisor source in `tests/ga_tests/supervisor_cli_watchdog/supervisor-signature.pin`; the selftest goes red on a Supervisor version bump until it is re-checked. Proof: host suite `supervisor_cli_watchdog` (38 checks, mutants red). The source fix is greenautarky/ha-supervisor#53 (waits for the next Supervisor bump).

## Unreleased (feat/1.6-haos18): the host firewall drops ingress on EVERY non-trusted interface, uplinks included (Odoo #1647)

`ga-firewall-gate` named the interfaces to drop on (the LAN ones), so an interface nobody listed, such as the modem uplink, was outside the filter. The model is inverted to default-deny: lo, the mesh (wt0, tailscale0) and the container bridges (hassio, docker0, br-*, veth*, wpan0) are accepted first, the LAN interfaces get the 22222/80/8123 allowlist, every other interface is dropped; replies to the device's own connections pass (ct established,related). The chain policy stays at accept because nft loads atomically and a fail-closed policy could cut the only management path; a load failure is now logged at err level and published as `ruleset_loaded: false`. Proof: board_firewall FWB-16/17/18 plus four must-flag fixtures, and a kernel-netns run of the real gate (uplink ports dropped, LAN 22222/8123 unchanged).

## Unreleased (feat/1.6-haos18): the registry-mode CVE image scan is board-aware (Odoo #1618)

`scripts/scan-cves.sh --images` fixed the arch to armv7 (tinker) and the pin file to the iHost's, so a DSGW-210 bake's aarch64 images were not scanned at all (the ga-ops pre-check said "NOT RUN"); run by hand it scanned the wrong (armv7) images and passed. It now takes the add-on pin file, `BR2_PACKAGE_HASSIO_ARCH` and `BR2_PACKAGE_HASSIO_MACHINE` from the board (`GA_BOARD`, default iHost; `scripts/lib/tree-paths.sh` + the board's defconfig, the pattern of `check-images.sh`), derives the trivy/syft platform from the arch, and refuses (exit 2) an unknown board, an unreadable arch on a non-iHost board, or an arch with no known platform. The summary names `images.board` and `images.arch`. Also fixed on the way: the Core version lookup `.homeassistant.<machine>` crashed jq for a machine with a hyphen (`qemuarm-64`), and a defconfig without a channel ended the script silently instead of reporting "no channel". Before: `ga_default_addon-aarch64:2.1.6` (fixable CRITICAL in the Go stdlib of tempio) was invisible to the pre-check. After: it blocks (exit 1); the current DSGW pins are clean. Fixtures: `tests/gates/cve-gate/scan-cves-board-fixtures.sh` with two recorded trivy reports (`fixtures/board/`), run by `cve-gate-selftest.yaml`.

## Unreleased (feat/1.6-haos18): an -rcN bake reads line/1.6/rc.json, devices keep polling stable.json (Odoo #1610)

The bake used to read the device-facing `line/1.6/stable.json`, so baking rc3 with Supervisor 2026.10.5.1 meant publishing that Supervisor to every 1.6 device first (2026-11-06). Now a `BOSv1.6.N-rcM` label bakes `line/1.6/rc.json` (new patch 0134; the rule is `buildroot-external/package/hassio/bake-source-file.sh`, also called by gen_expected.sh, scan-cves.sh and the ga-ops channel guard). `HASSIO_VERSION_URL`, `/etc/ga-version-url` and `updater.json` still name the stable line; `version.json` carries `channel` = the device channel and `bake_source`. Finals bake the proven stable.json. stable.json moves only through ga-ops `promote-line-channel` after the K31 gate. Fixtures: `tests/gates/rc_bake_source/selftest.sh`.

## Unreleased (feat/1.6-haos18): CVE image scan finds the bake's channel without the haos/ checkout

`scripts/scan-cves.sh --images` took the channel URL from `hassio.mk` via the haos/ submodule and failed ("no HASSIO_VERSION_URL in hassio.mk") wherever the submodule is not checked out (the weekly shipped-image re-scan). It now reads the `HASSIO_VERSION_URL ?=` line that GA patch 0131 adds, from the patch set (`apply-haos-patches.sh --list`): the same line the bake builds with, so Core, Supervisor and plugins come from the same `line/1.6/<channel>.json`. Zero or conflicting definitions: broken scan (exit 2), never a guess. Fixtures: `tests/gates/cve-gate/scan-cves-bake-url-fixtures.sh`.

## Unreleased (feat/1.6-haos18): WiFi first boot — no self-inflicted reconnect, one NM defaults section that NM reads, no-uplink evidence

- **The powersave assert no longer tears the link down.** Observed on fresh-flash first boots: ~13 s after wlan0 first associated, `ga-wlan0-powersave-assert` found the install profile's powersave at `default` and ran `nmcli connection up` (deauth + reconnect), racing the openstick auto-connect scan. NetworkManager 1.50.2 cannot reapply `802-11-wireless.powersave` on a live link (`can_reapply_change` in `nm-device-wifi.c` whitelists only seen-bssids, mtu and wake-on-wlan), so a re-activation is always a reconnect. Now: profile `default` with the global `[connection-wifi-defaults]` wifi.powersave=2 (the effective value; was a standing false positive) is OK and untouched, with the driver reporting off as fallback if the global is unreadable; a connection still activating is waited for (bounded 30 s) and otherwise left alone; a real mismatch is persisted with `connection modify` and switched off at runtime with `iw dev wlan0 set power_save off`, no re-activation. The LTE-standby behaviour (`ok`/`fixed`, LSB-30/31) is unchanged.
- **The install WiFi profile ships `powersave=2`** (`[wifi]` in `GreenAutarky-Install.nmconnection`), so the first association already has it. The build-time PSK injection is unaffected. Existing devices keep their overlay copy (seed-if-absent); the assert covers them.
- **`50-ga.conf`: removed `wifi.hidden` and `connection.autoconnect-priority` from `[connection-wifi-defaults]`.** NM 1.50 has no global default for either (it logged "unknown key" for both) so they never took effect; nothing changes in behaviour. Priorities live in the profiles (install -10, openstick hop 10).
- **New `ga-firstboot-noupl-rescue` timer/service (+3 min after boot, once per boot).** With no default route or NM's connectivity probe not `full`, it writes `journalctl -b`, dmesg, `ls /sys/class/net`, rtw/efuse dmesg lines, NM + helper-unit journal (ga-rtw-recover etc.), `nmcli -f all dev` and `nmcli con show --active` to `/mnt/data/ga-firstboot-noupl-<bootid>.txt` (bounded, newest 3 kept, never blocks boot).
- **`iw` is now in the iHost image (`BR2_PACKAGE_IW=y`).** It was missing, so the assert's live disable and `ga-wifi-watchdog`'s rssi/link reads silently did nothing. Without `iw` the assert now logs a WARNING ("live disable unavailable — takes effect at next activation") and returns `pending-next-activation`, never `fixed`. A global default it cannot read (empty/unparseable `NetworkManager --print-config`) is logged at error level; the global is taken from the `[connection*]` section that applies to wifi, tested against captured real NM 1.50.2 output. Rootfs size effect of iw is not measured (needs a bake).
- Rescue hardening: file created 0600 (journal contents are not secret-filtered), time budget (140 s) fits the 200 s unit timeout, orphaned `.tmp` cleaned, write/move failures logged, NM connectivity `unknown` is "unverified" (not "no uplink"), skipped on boards without nmcli/ip.
- Tests: `tests/ga_tests/wifi_firstboot/selftest.sh` (62 checks against the live files, in lint.yml; the original checks gave 16/36 on the pre-change files), LSB-33, WIFI-05/06 updated.

## Unreleased (feat/1.6-haos18): containerd 2.3.6 -> 2.3.7

- **containerd is lifted to 2.3.7 by the container version floor.** Before: containerd 2.3.6, inside four published medium advisories (GHSA-5p7c-hggf-c748, GHSA-8647-2jxj-p2rc, GHSA-hc94-p972-ch66, GHSA-vwhp-8p66-mq4f; all fixed in 2.3.7), flagged by the upstream watcher. After: `CONTAINERD:containerd:2.3.7` in `buildroot-external/container-floor.mk` (floor raised from 2.3.6); it switches itself off once the buildroot submodule pins >= 2.3.7. Hash file `patches/containerd/containerd.hash` names the 2.3.7 go2 tarball. docker-engine 29.8.2 vendors the containerd 2.3.x client (v2.3.6) and its CI uses containerd v2.3.6, so a 2.3.7 patch release is the same API line. Go: containerd 2.3.7 needs Go 1.26.8, the build uses >= 1.26.9.
- Gate `scripts/check-container-floor.sh` pins MIN_CONTAINERD=2.3.7; fixtures `tests/gates/container_floor/selftest.sh`.

## Unreleased (feat/1.6-haos18): xz 5.6.4 -> 5.8.4 (host-xz and target xz)

- **xz is lifted to 5.8.4 by a version floor.** Before: the buildroot submodule pins xz 5.6.4, inside three published advisories (GHSA-5qpq-xqfv-j9pg, GHSA-6cc8-p5mm-29w2, GHSA-x872-m794-cxhv; all fixed in 5.8.4) and covered by time-limited acknowledgements in the upstream watcher. After: `buildroot-external/xz-floor.mk` (same mechanism as `go-floor.mk`, included from each board's `local.mk`) overrides `XZ_VERSION` before the package infrastructure bakes it in, for host-xz (squashfs/erofs/RAUC bundle tooling) and the target; it switches itself off once the submodule pins >= 5.8.4. The hash file `buildroot-external/xz-floor/xz.hash` carries the 5.8.4 tarball (checked against the upstream detached signature) and licence-file hashes. HAOS 18.4's buildroot already carries the 5.6.x backports (package patches 0001-0007); they are not applied to 5.8.4 (the package dir is redirected, see xz-floor.mk).
- Gate `scripts/check-xz-floor.sh` evaluates the effective version with make against a pinned minimum and holds floor, hash file, package-dir redirect and `local.mk` include together. Fixtures: `tests/gates/xz_floor/selftest.sh` (3 must-pass, 12 must-fail, live tree).

## Unreleased (feat/1.6-haos18): HAOS base 18.3 -> 18.4

`haos` submodule moves to the upstream 18.4 release tag. OS version 18.4.1.6 (HAOS 18.4 + GA suffix 1.6; board markers unchanged). Upstream: buildroot 2025.02.19, Go 1.27.3, docker-engine/cli 29.8.2 and containerd 2.3.6 (GA container/Go floors now equal or below the submodule and switch themselves off), kernel 6.18.58 (iHost stays on its own 6.12.115, DSGW-210 on 6.18.54), new kernel patches (HW VLAN tag insertion, IPv6 reachability-test option) verified to apply to 6.12.115 and 6.18.54. The iHost docker-engine patch mirror is now a byte-identical copy of HAOS 18.4's rebased patch (pin updated). EROFS deduplication is dropped on both GA boards as upstream did (erofs-utils bug); rootfs size is only observable at a bake. Not taken over: upstream's U-Boot boot-tries refill (#5054), the boards carry their own boot scripts.

## Unreleased (feat/1.6-haos18): revert VCCIO5 to 1.8 V for BOSv1.6.0-rc2

The 3.3 V VCCIO5 supply (Ethernet/MDIO bank) of BOSv1.6.0-rc1 is reverted to `vcc_1v8` as in BOSv1.5.3. On a bench unit with a working PHY, same port and cable, 3.3 V made the RMII link flap, MDIO read garbage and the PHY go missing; 1.8 V is stable. The only Linux DTB difference between BOSv1.5.3 and BOSv1.6.0-rc1 was this supply. The stock vendor DT says 3.3 V, but that value does not work with our 6.12 kernel; the cause is an open question until clarified. The U-Boot DT now carries the same I/O-domain set as the Linux DT, and `check-ihost-iodomains.py` pins that measured known-good set instead of the stock values (a VCCIO5 change needs a hardware measurement first).

## Unreleased (feat/1.6-haos18): the image CVE scan reads HAOS 18.x OCI archives

HAOS 18.x bakes container images as OCI archives (`skopeo … oci-archive:`), 16.x as docker-archive, under the same file name. `scan-cves.sh` handed every tarball to trivy as docker-archive, so all 15 images of the first BOSv1.6.0-dev1 bake came back "unable to initialize archive image" and the gate (correctly) refused. The format is now read from the archive content; an OCI archive is extracted to a layout directory, scanned, removed. An unrecognised archive is counted unscannable, never guessed. Self-test `scan-cves-image-format-fixtures.sh` reads the live function.

## Unreleased (feat/1.6-haos18): hold ga_manager 0.264.0 for the BOSv1.6.0-dev1 bench bake

The store lock-step gate wants the store's 0.264.0, the source-drift gate refuses a pin behind the published 0.268.0 unless declared. Declared hold until 2026-11-13: 0.265.0-0.268.0 enter the store with the BOSv1.6 store cut (the store is what field devices pull).

## Unreleased (feat/1.6-haos18): add-on pins in lockstep with the store

ga_manager 0.264.0, ga_default_addon 2.1.6, ga_hmvapp_addon 2.6.2 via `scripts/repin-addons.py` (check-versions was red on the branch: pins lagged the vibe_addons store).

## Unreleased (BOSv1.6.0): the 1.6 line has its own channel path and a bakeable label (WP8)

- **The image reads its Supervisor/Core/plugin set from `haos-version/main/line/1.6/`** (patch 0131 default `HASSIO_VERSION_URL`), not from `main/`. `main/` keeps serving every 1.5.x device; only a 1.6 image carries the new `/etc/ga-version-url`. The channel files and their lint live in haos-version (`line/1.6/`, `scripts/check_line_channel.py`).
- **`scripts/check-version-url-scope.sh`** accepts the line path for BOSv1.6.N releases (finals included, the path is permanent) and refuses it for any other release, and refuses a BOSv1.6 release that carries `main/`. Fixtures: 7 new cases in `tests/gates/version_url_scope/`.
- **Marker `BOSv1.6.0-dev1`** (version.yaml, expected.env regenerated) so the ga-ops bake of this branch passes its "merge first, then bake" label check; **DSGW-210 defconfig declares its channel** (`BR2_PACKAGE_HASSIO_CHANNEL_STABLE=y`, same value the Kconfig default gave) because the bake guard refuses an undeclared one.
- Not an OTA or device release: the first CI bake of this branch, both boards, stays on the builder.

## Unreleased (BOSv1.6.0): RAM-only journal with a bounded failure trail, both boards (Odoo #1256, option C; forward-port of #860)

- **journald is `Storage=volatile` (`RuntimeMaxUse=64M`) on the iHost and the DSGW-210.** On HAOS 18.x upstream owns `/etc/systemd/journald.conf` (`Storage=auto`, and it bind-mounts `/var/log/journal` onto the data partition, so `auto` means persistent). The GA value sits in the drop-in `journald.conf.d/00-ga.conf`. Before: the board drop-ins `ihost.conf` / `dsgw210.conf` sort after it and set `Storage=auto`, so the effective journal was persistent on both boards, whatever the GA drop-in said. After: the board drop-ins set only compression and rate limits; the effective value is volatile on both boards.
- **Behaviour change for the DSGW-210:** the board kept a 1G persistent journal (`SystemMaxUse=1G`). It is now RAM-only like the iHost. The previous boot's evidence is the failure-trail dump below plus the pstore/ramoops crash record the board already keeps.
- **`ga-journal-dump` and its three triggers, as on `release/1.5` (#860):** clean shutdown/reboot (`ga-journal-dump-shutdown.service`, ExecStop), right before `rauc install` (`ga-rauc-install`, `ga-rauc-install-older`), and `ga-boot-check` on an unclean previous boot. At most 2 MiB uncompressed per dump, gzip, newest 5 kept in `/mnt/data/journal-dump/`. New on this branch: the pstore section also reads the newest records `systemd-pstore` already moved to `/var/lib/systemd/pstore` (it empties `/sys/fs/pstore` early in boot, often before `ga-boot-check` runs).
- **Behaviour change for support:** `journalctl -b -1` no longer exists. Read the previous boot's trail with `zcat /mnt/data/journal-dump/dump-*.log.gz`. Journal files written by earlier releases stay on the data partition untouched.
- **Checks judge the EFFECTIVE value.** New `scripts/lib/journald-effective.sh` merges a board's rootfs overlays in its defconfig's `BR2_ROOTFS_OVERLAY` order and reads journald settings as journald does (main file, then all drop-ins sorted by file name, last assignment wins). Gate `tests/gates/journald_volatile` runs the live check per board (17 must-fail trees, 5 must-pass trees, the live script over an oversized fake journal, a mutant with the caps removed); build tests JD-B01..07 use the same helper; device test JD-01 reads which journal files journald has open instead of grepping a config file.
- **Not yet proven on a device:** the 1 h A/B, the Loki arrival test, a clean-flash reboot/rollback test, and a forced failure on the DSGW-210 are separate packages.

## Unreleased (BOSv1.6.0): the Supervisor AppArmor profile is baked with a pinned sha256 and loaded from the image (Odoo #1281, AA1 + AA2)

- **Both boards (iHost, DSGW-210):** the profile lives in the GA layer (`buildroot-external/apparmor/hassio-supervisor`, the bytes 1.6 builds pre-seeded until now) with its sha256 in one file (`hassio-supervisor.sha256`). `post-build.d/89-apparmor-profile.sh` installs it at `/usr/share/ga-apparmor/hassio-supervisor`; the data partition pre-seed copies it instead of downloading `apparmor_<channel>.txt` (patch 0132). One verifier (`scripts/verify-apparmor-profile.sh`) for all of them: a profile that differs from the pin stops the build.
- **`haos-apparmor` loads the baked copy on every boot** and downloads nothing. Before: it loaded `/mnt/data/supervisor/apparmor/hassio-supervisor` and downloaded it when missing. After: a data copy that differs is replaced by the baked one (warning), a missing or unloadable baked profile exits 1, a data copy that cannot be written (full or read-only data partition) is a warning and does not stop the load, add-on profiles load as before. `haos-supervisor.service` keeps upstream's soft `Wants=`/`After=` on `haos-apparmor.service`: a profile that fails to load is a loud error in `haos-apparmor`, but does not stop the Supervisor (and with it every add-on). The build check AA-PIN-03 fails on any hard dependency (`Requires=`/`BindsTo=`/`Requisite=`/`PartOf=`).
- Not changed: the Supervisor's own profile update before a Supervisor self-update (separate item, Supervisor stream); it no longer outlives a reboot.
- Fixtures: `tests/gates/apparmor_pin/selftest.sh` (29 cases: must-fail one rule added / no profile / no or two or malformed pins, hook and pre-seed refuse; must-pass the pinned profile; AA-PIN-01..03 red/green; the pin in exactly one tracked file). Red without patch 0132: 10 of 29. `tests/ga_tests/apparmor_profile` AAP-01..13 (red on the upstream script: 9 of 13). Device checks SUP-15a/b (profile enforced, data copy = baked).

## Unreleased (BOSv1.6.0): ga_manager pin follows release/1.5 (0.254.0)

- `addon-images.json`: ga_manager 0.253.0 → 0.254.0, the version BOSv1.5.2-rc3 pins (#879) and the vibe_addons store already serves. check-versions requires the bake pin and the store to agree.

## Unreleased (BOSv1.6.0): the device reads the NetBird setup key from the boot partition and deletes it after a confirmed join (Odoo #1280, step 1)

- **Both boards (iHost, DSGW-210):** `ga-netbird-register` takes the setup key from `/mnt/boot/ga-netbird-setup-key` (written by the flasher; contract in `docs/NETBIRD-SETUP-KEY.md`) and falls back to the baked `/usr/share/ga-netbird/setup-key`. Before: only the baked key was read. The image still bakes the key; that stops in a later step, after the flasher writes the file.
- **The key file is deleted only after a confirmed join** — `netbird status` shows Management connected and a NetBird IP — never on `netbird up`'s exit code alone. A failed or unconfirmed join keeps the file and retries (exit 1, every 60 s).
- **No key is loud:** before, the unit was skipped (`ConditionPathExists`) and the script exited 0 with a warning. After: err-priority journal lines and exit 78; `RestartPreventExitStatus=78` keeps the unit failed instead of restarting it every minute. NB-REG-02 checks the new unit shape.
- Fixtures: `tests/ga_tests/netbird_reg/selftest.sh` NBR-00..20 drives the live script with a stub `netbird` (CI host-suites). Red on the pre-change script and unit: 16 of 21. Device test NB-REG-D-08: no key file left on a joined device.

## Unreleased (BOSv1.6.0): the start-password bake accepts only a complete SHA-512 crypt hash (ADR-0039 D2)

- **Both boards (iHost, DSGW-210):** `post-build.d/80-root-password.sh` and `post-fakeroot.sh` check `ROOT_PW_HASH` against the same pattern `ga-root-shadow` uses at runtime (`$6$`, optional `rounds=`, 1-16 salt characters, 86 hash characters, one line). Anything else stops the build before `/etc/shadow` is written. Build-time only; an image built from a well-formed secret is unchanged.
- Fixtures: `ihost_root_password` IHPW-06 (must-fail: empty, plaintext, `$1$`, truncated / over-long `$6$`, `:`, two lines, trailing space, for both scripts), IHPW-10 (must-pass: an `openssl passwd -6` hash generated at test time and the `rounds=` form), IHPW-09 (the bake pattern equals the runtime pattern, read from both scripts); `dsgw_console` DCON-06/10/11 the same for the DSGW board.

## Unreleased (BOSv1.5.2): HW-09 checks the Zigbee UART, not the LED MCU (Odoo #1134)

- **HW-09 asserts `/dev/ttyS4`.** Before: the test checked `/dev/ttyS3`, which is the LED MCU, so it stayed green on a device whose Zigbee UART (`ttyS4`, the port z2m is configured on, PROV-02) was missing. After: `[ -c /dev/ttyS4 ]`; `test_spec.md` updated. Test-only; no image content changes.

## Unreleased (BOSv1.5.1 final fix)

- **Open-work gate: knows which branch is being baked.** Before: `preflight-open-work.sh` counted every open pin PR regardless of target branch, so a bake of `release/1.5` would have been blocked by (or, the other way round, not told about) PRs for the wrong branch. After: with `BAKE_REF` set (ga-ops bake `ref` input) only PRs that target that branch count; unset keeps the old behaviour. Build-time tooling only, nothing changes on the device. Fixtures: `tests/gates/prebake_open_work/selftest.sh` PBO-11..14 (red on the old script: PBO-11).
- **CVE gate: the CPE-coverage quota no longer counts Go module components.** Before: #801 added 502 Go module components (purl `pkg:golang/…`, no CPE by design) to the OS SBOM, the quota fell from ~62 % to 17 % and the final bake stopped with "BROKEN SCAN". After: components tagged `ga:go-binary` are left out of the denominator (they are covered by GOTC-05); packages without a CPE still break the scan, untagged `pkg:golang` entries still count. Fixtures: `tests/gates/cve-gate/scan-cves-go-quota-fixtures.sh` (red on the old script: 1 of 3).

## BOSv1.5.1 — final (prepared 2026-10-15)

Maintenance release on top of BOSv1.5.0. It contains every section below up to the BOSv1.5.0 release heading.
Proven on BOSv1.5.1-rc1 to -rc4 (clean flash on the staging canary). Headline changes: the device keeps its mesh
path alive (watchdog), a Zigbee2MQTT NWK frame-counter guard (#1221), a telemetry profile switch no longer deadlocks
the shippers, the rootfs Go binaries are built with Go 1.26.9 and updated module floors, onboarding 2.12.2, and two
build-time additions (Go modules in the SBOM, a U-Boot age policy).

### Added - bootloader version policy: U-Boot age bound in the CVE scan (#804)

- Build/scan only; nothing on the device changes.
- `scan-cves.sh --sbom --strict` reads the shipped `uboot` component and flags it when it is more than 12 months older than the scan month; an unreadable version is a broken scan; a build without a `uboot` component reports "not checked".
- The build treats the flag like any other D1 policy block through `cve-enforcement.conf`, which is currently in `report` mode (banner, bake continues). Tracked U-Boot findings are listed in `os-tracked-uboot-cves.txt` and `summary.json`.
- Tests: `tests/gates/cve-gate/scan-cves-scope-fixtures.sh` (FX-UBOOT-OLD/NEW/EDGE/UNREADABLE against the live script).

## BOSv1.5.1 — the device keeps its mesh path to ga-tools alive (Odoo #1263)

### Added - SBOM: Go module components (Odoo #1272, part 1)

- Build/SBOM only; nothing on the device changes.
- `images/sbom-cyclonedx.json` (CycloneDX 1.6) listed the ~198 Buildroot packages and no Go module. `generate_sbom` now reads the build info of every Go binary in `target/` (`ga_go_scan_mods`, the same reader GOTC-05 uses; new `scripts/go-sbom-merge.py` only parses its output) and adds one component per module, `purl` `pkg:golang/<module>@<version>`, a `ga:go-binary` property naming the binary, and a `dependsOn` edge from the Buildroot package that installed the binary (`build/packages-file-list.txt`). A binary no package owns attaches to the root component and is named in the log. Runs before cve-check.
- Fails loudly: Go binaries but zero modules extracted, no Go binaries at all, or no host `go` makes `generate_sbom` return 1, which `assert_prod_sbom` turns into a failed bake (no silent package-only SBOM).
- Tests: `tests/ga_tests/build/go_sbom/selftest.sh` (lint.yml) - recorded buildinfo fixtures, must-fail fixtures, seam over a stub `go`, generate_sbom wiring, four mutants.


### Fixed - device suite: HEAT-06/07 and MESH-04 were red by construction on every device (BOSv1.5.1-rc1/rc3 on K31, 2026-10-13)

- Test-only change (`tests/ga_tests/heating`, `tests/ga_tests/mesh_watchdog`); no heating behaviour, add-on or UI touched.
- HEAT-06: the suite judged a `sensor.hm_*` snapshot taken at the start of the run. HEAT-02's 120 s broker tap (#774) runs in between and a decision is valid for 120 s, so the check expired by construction. HEAT-06 now re-reads Core's states immediately before judging and fails closed when the re-read fails.
- `rooms_with_sensor()` (HEAT-03/06/07): counts rooms with a non-null `room_sensor` (or, on an older component, a `sensor.*` temperature_source), not "anything but valve". `house_average` rooms have no decision by ADR-0021 section 3 and were demanded one.
- MESH-04: read `NextElapseUSecMonotonic`; the timer is OnBootSec/OnUnitActiveSec, so `NextElapseUSecRealtime` is always empty.
- Selftests: fixtures stale-snapshot (must-pass, plus a fail-closed refetch fixture), house_average (must-pass), sensor room without decision (must-fail), two mutations of the live test.sh, and MWD-80..86 (MESH-04 command extracted from the live test.sh, red/green/old-check-red).

### Changed — runc: reasoned, time-boxed GOTC-05 exemption instead of the x/net bump (BOSv1.5.1-rc3 bake failed building runc 1.4.3)

- Cause: #796 hooked runc into go-modbump; the bake then failed compiling runc 1.4.3 (`libcontainer/specconv/spec_linux.go: unknown field IsDefault in struct literal of type config.Device`) - the x/net bump moved a second module to a version runc 1.4.3 does not build against.
- Evidence (Go 1.26.9, tags `cgo static_build seccomp`, runc 1.4.3 sources): `go list -deps` reaches exactly one package of golang.org/x/net, `golang.org/x/net/bpf` (no http2/html/idna/dnsmessage from the module); `govulncheck` in source and binary mode lists all 15 x/net advisories (incl. GO-2026-6612) as module-level only, none called. Details in the PR body.
- Fix: the `RUNC_GA_MODBUMP` hook and its two go.sum pins are removed again; `buildroot-external/go-modfloor.exempt` carries ONE exemption (usr/bin/runc, golang.org/x/net v0.43.0, 15 advisory ids, reason, expires 2026-11-30). GOTC-05 honours it only for that binary, that module and exactly that version, and goes red after the expiry date (even if runc no longer needs it) or when runc's x/net version changes. GOTC-IN-10 pins the entry, the version and the latest expiry in `inputs_check.sh`, so editing the file alone cannot extend it; GOTC-IN-09 fails if runc ever has a hook AND an exemption.
- Tests: exemption fixtures (honoured before expiry and on the expiry day, red after, red on any other version, other binary, other path, other module), four mutants of the exemption logic, and three seam cases through the live GOTC block.

### Fixed — ga-services.conf: the /mnt/data override layers on the baked default in every reader; the mesh watchdog is no longer blind

- Cause: `ga-mesh-watchdog` read `/mnt/data/ga-services.conf` INSTEAD of `/etc/ga-services.conf`. The staging seed writes a partial override
  (fleet values only), so on every such device `GA_SERVICES_IP` was unset, the watchdog stayed at `unknown` and measured nothing.
  The same shape had been fixed by hand in `ga-enroll`, `ga-telemetry-env`, `ga-resolve-ota` and `ga-update-hosts` (#590); the watchdog copied the old shape.
- Fix: one shared loader, `/usr/libexec/ga-services-conf.sh` (`ga_load_services_conf DEFAULT OVERRIDE`): baked default first, override on top
  (override keys win, missing keys fall back). Used by `ga-enroll`, `ga-telemetry-env`, `ga-resolve-ota`, `ga-update-hosts` and `ga-mesh-watchdog`;
  `ga-publish-services` already falls back per key and is unchanged.
- The watchdog now reports a missing services address, a missing config or a missing loader at error level on EVERY tick
  (it was a single warning on the transition into `unknown`, then info), with the reason in the published `detail`.
- Tests (host, CI): `tests/ga_tests/services_config/layering.sh` (loader: partial / full / no override / no default / neither, plus a sweep that
  fails if any script hand-sources the conf again); `tests/ga_tests/mesh_watchdog/selftest.sh` MWD-70..77 (partial override measured and
  overridden key wins, full, none, loud unknown). Red on master: MWD-70, 71, 74, 76, 77.

### Security — vendored golang.org/x/{net,crypto,text,mod} in the rootfs Go binaries

- The Go 1.26.9 floor does not touch the modules that Go packages vendor: they come from whatever the upstream `go.mod` resolved to, so
  containerd, docker, netbird and telegraf carried x/net and x/crypto releases below the fixed ones. Advisories: GO-2026-6612 (Critical, fixed in x/net 0.60.0),
  GHSA-rm3j-f69w-wqmq (Critical, fixed in x/crypto 0.52.0), and the High ones fixed by the same releases (GO-2026-6603, -6610, -6611, -6617,
  -5942, -5026 in x/net; GO-2026-6354, -6355 in x/crypto; GO-2026-5970 in x/text; GO-2026-6179, -6180 in x/mod).
- **Build**: `buildroot-external/go-modfloor.mk` lists the floors (x/net 0.60.0, x/crypto 0.57.0, x/text 0.42.0, x/mod 0.41.0 - one mutually
  consistent set, x/net 0.60.0 itself requires x/crypto 0.57.0). `scripts/go-modbump.sh` runs as a POST_PATCH hook of netbird, telegraf,
  os-agent, containerd, docker-engine and docker-cli, lifts every floored module that the package's module graph contains below its floor
  (`go get module@floor`, re-vendor), never adds a module the package does not use, never lowers one, and fails when anything is still
  below the floor afterwards. The floor releases are hash-pinned in `go-modfloor.sum`. runc links none of the four and is not hooked.
  The recorded Go stamp of an output tree now includes a hash of the floors, their pins and the script, so an `update` bake dircleans the Go
  packages when a floor changes (`ga_go_stamp_id`). These six packages now need the Go module proxy at patch time (cached under `$(DL_DIR)/gomod`).
- **Gate**: GOTC-05 reads `go version -m` of every Go binary in `target/` and fails when a floored module is below its floor, when a floored
  module is replaced by another module, and when it read no floored entry at all. `inputs_check.sh` pins minimum floors (GOTC-IN-07),
  the hash pins (IN-08) and requires the hook on every enabled Go package (IN-09). Fixtures: must-flag and must-pass `.mods` scans, mutants of
  the live verdict, the stamp/rebuild trigger, and the GOTC block of `run_build_tests.sh` itself over a stub `go`
  (`tests/ga_tests/build/go_toolchain/selftest.sh`, CI).

### Fixed — the Go module floor hook no longer aborts the bake on the transitive requirements of the floor set

- Cause: lifting x/crypto to 0.57.0 and x/text to 0.42.0 pulls x/sys 0.48.0, x/sync 0.23.0 (and x/term, x/tools, x/telemetry in some packages); `go-modfloor.sum` pinned only the four floor modules.
  Buildroot's Go has no `go.env`, so `GOSUMDB` is empty and `go` stopped with `verifying go.mod: missing GOSUMDB` in the containerd hook (BOSv1.5.1-rc3 bake).
- Fix: `go-modfloor.sum` now pins the complete module set the bump needs (module and go.mod hash of every transitive requirement, taken from sum.golang.org-verified runs on the real package sources of netbird, telegraf, os-agent, containerd, docker-engine and docker-cli).
  `scripts/go-modbump.sh` no longer depends on the environment's checksum database (`GOSUMDB=off`, `GOENV=off`) and, after the bump, fails with the module name if any `go.sum` line is neither upstream's nor pinned (no trust on first use).
  `scripts/go-modfloor-discover.sh` lists the pins a new package version needs.
- Gate: `tests/ga_tests/build/go_toolchain/hook_selftest.sh` (MH-1..4 over a local module universe with a transitive requirement; three mutants of the live hook).

### Fixed — ga-sign-ssh-cert.sh mirrors certificate validity in UTC

- The fleet-manager ledger mirror posted the validity window exactly as `ssh-keygen -L` prints it: local time, no offset.
  The script now converts both instants to UTC ISO-8601 with a trailing `Z` before posting. Operator tooling only; no image change.
  Gate: `tests/gates/ssh_cert_plane/mirror_utc.sh` (fixture output in CEST, CET and UTC; red before the fix).

### Security — Go 1.26.9 for the rootfs Go binaries (Odoo #1231)

- The buildroot submodule pins Go 1.26.8; GO-2026-6604 and GO-2026-6612 (Go stdlib) are fixed in Go 1.26.9
  (https://vuln.go.dev/ID/GO-2026-6604.json, https://vuln.go.dev/ID/GO-2026-6612.json). `buildroot-external/go-floor.mk`
  raises Go to the floor `GA_GO_VERSION_FLOOR` (1.26.9) for `ga_ihost_full_defconfig`, loaded before `package/*/*.mk` through
  `buildroot-ihost/local.mk`; tarball hashes are in `buildroot-external/patches/go-src` and `go-bin`. It is a floor: a
  submodule that moves past it is followed, never downgraded.
- **Build**: the GOTC guard (`scripts/lib/go-toolchain.sh`) expects the raised version, so `update` bakes dirclean every Go
  package once. New GOTC-04 fails a Go binary older than the floor; `tests/ga_tests/build/go_toolchain/inputs_check.sh`
  (lint.yml) asks buildroot which host-go version the config resolves to.

### Security — libglib2 and xz (Odoo #1206, #1207)

- **libglib2 2.82.5**: upstream fixes for CVE-2025-13601, CVE-2025-14512 and CVE-2026-58010 to CVE-2026-58016
  carried as nine patches in `buildroot-external/patches/libglib2/` (upstream fixed them in 2.84.1 to 2.88.1 and
  main; the buildroot submodule pins 2.82.5). The CVEs are declared in `buildroot-external/external.mk` so the SBOM
  shows them as resolved. CVE-2025-4056 is Windows-only code and not built.
- **xz 5.6.4**: the two upstream v5.6 branch commits for GHSA-5qpq-xqfv-j9pg (fixed in 5.8.4) as patches in
  `buildroot-external/patches/xz/`. xz stays: it is the only compression library systemd is built with.
- **Build**: `scripts/lib/pkg-inputs.sh` dircleans libglib2 and xz (and fluent-bit, for its configure options) on a reused output tree when our
  patches or fluent-bit's configure options for them changed; buildroot tracks neither, so an `update` bake would
  have kept the old binaries.

### Security — fluent-bit built without the Forward plugins (Odoo #1205)

- **fluent-bit 3.2.10** is built with only the plugins the shipped configs use (`FLUENT_BIT_GA_PLUGINS` in
  `fluent-bit-config.mk`: inputs systemd, tail, kmsg, exec and the storage backlog; filters grep,
  record_modifier, modify; output loki), so the Forward output of GHSA-jrp8-r9hx-gf73 / CVE-2026-61674, which has
  no patched upstream version, is not in the image. `libfluent-bit.so` (3.6 MB, nothing links it) is no longer
  installed. The `modify` filter is in the list because tier-0 (ga-telemetry-config) uses it.
- **Guard**: `scripts/fluent-bit-plugin-guard.sh` runs at build time on the installed binary (build test
  FB-PLUG-01) and in CI over every shipped config including ga-telemetry-config at its pin
  (`tests/gates/fluent_bit_plugins`): a plugin that is named but not built, or a Forward plugin, fails.

### Added — `ga-mesh-watchdog`: probe, then down/up, restart, at most one reboot per 24 h

Every 2 min the device probes ga-tools over `wt0` (fleet port and MQTT port; the address comes from
`ga-services.conf`). Any answer, including "connection refused", counts as a working tunnel. After three dead
ticks it escalates one step at a time: `netbird down/up`, then `systemctl restart netbird` after 10 min, then one
reboot once the path has been dead for 2 h, at most one per 24 h (ledger in `/mnt/data/netbird`). It does
**nothing** while the NetBird management or signal endpoint is unreachable, because an established tunnel can
survive a cloud outage and a restart would throw it away. It also holds during an OS install and while a
reboot or shutdown is already queued. Each action, and "RECOVERED by <step>", is logged at warning and shipped
by tier-0 (`fluent-bit-tier0-os.conf`, PRIORITY 0-4 only). The verdict is published to
`/share/ga-mesh-watchdog.json`, using the schema-v1 keys of #568 plus the ladder fields.

### Changed — the mesh watchdog's reboot stage is OFF by default

`GA_MESH_WD_REBOOT=0` in `ga-services.conf`: the ladder stops after the netbird restart and reports
`reboot_disabled`. Without a second mesh peer the device cannot tell its own broken tunnel from a
ga-tools outage, and a long ga-tools outage would reboot the whole fleet. `GA_MESH_WD_REBOOT=1` (in the
`/mnt/data` override) enables the stage. Optional `GA_MESH_FALLBACK_PEER` / `GA_MESH_FALLBACK_PORTS` give the
cross-check peer: when it answers over `wt0`, the device never reboots (`fallback_alive`).

### Fixed — HEAT-02 counts `/set` on the broker and fails when it inspected nothing (Odoo #1232)

HEAT-02 ("one sender per valve") counted `zigbee2mqtt/<ieee>/set` lines in the z2m container log. Those are info
lines, and ga_zigbee2mqtt 2.12.1-8 logs at warning (kept: it is an SD-write decision), so on BOSv1.5.0-rc7 the test
passed with "0 messages" without looking at anything. It now subscribes on the broker as z2m's own MQTT user for 120 s
and counts `/set` per valve there. It fails when the subscription delivered nothing (it also subscribes to the
retained `zigbee2mqtt/bridge/state`, so a working subscription always delivers at least that message) and when no z2m
credential is readable. The selftest has three new must-fail fixtures: a second sender, a broker that refuses the
subscription, and a missing credential. The old test passed all three.

### Fixed — a runtime telemetry-profile switch no longer deadlocks the log and metric shippers (Odoo #1227)

On BOSv1.5.0 every runtime change of the telemetry profile hung: `ga-telemetry-profile.service`, a oneshot ordered
before the shippers, ran a blocking `systemctl try-restart` on them; the restart waited for the oneshot and the oneshot
for the restart, with no start timeout. tier-0 stayed down until the oneshot was killed. A re-run then read back the new
profile while the old processes kept running, because the drop-ins were already on disk. Reproduced twice on a canary.
Now the boot unit (ordered, `--boot`) only queues restarts, and the `.path` starts a separate
`ga-telemetry-profile-runtime.service` that is not ordered against the shippers, restarts them and reads back what
each main process actually runs (`stale` + an error when it does not). Device test TPR-04 reads the running process
instead of the unit file; TPR-06 checks which unit the `.path` starts.

## BOSv1.5.0 — released 2026-10-12 (HAOS 16.3.1.10)

The first release for the stable channel since V1.2 (BOSv1.4.0 was released as an image on 2026-10-07 but never
promoted to stable). It contains every section below headed "BOSv1.5.0 —"; they accumulated as "Unreleased". Proven on
BOSv1.5.0-rc7: clean flash on the staging canary, OTA on two production canaries (2026-10-11).

## BOSv1.5.0 — the host takes control requests from ga_manager only out of the add-on's own data directory

### Changed — far fewer SD card writes from the telemetry shippers (Odoo #1224–#1227)

Measured on a bench device: the SD card took about 32 GB per day while idle,
two thirds of it from per-line `fsync` calls of the always-on log shipper and the
ext4 journal commits they forced.

- **ga-telemetry-config 1.1.0** (#750, #762): the tier-0 cursor databases run with
  `DB.Sync Off`, so there is no `fsync` per journal line. After a power cut a
  cursor can restart an input from its head: duplicates, never loss. The tier-0
  auth input keeps the security evidence and drops connection bookkeeping; the
  record is slimmed to the fields Loki needs.
- **Frequent timer units log at notice and above** (#751, `LogLevelMax=notice`).
  The two messages that report a state change (an uplink unparked, an uplink
  healthy again) were raised to notice so they stay.
- **telegraf's disk buffer no longer syncs every metric** (#752,
  `buffer_disk_sync = false`). Measured on telegraf 1.38.0: 1,984 → 4 `fsync`
  calls in 120 s. The buffer still survives an outage and a reboot.
- **Telemetry profiles** `normal` / `minimal` / `lte_saver` on the host side (#753).
  The host applies a profile only when ga_manager requests one; without a request
  it stays on `normal` and logs that at notice (ga_manager 0.239.0 sends none).
- **ga_zigbee2mqtt 2.12.1-8** (#754): log level warning, console output only, so
  full MQTT payloads are no longer written at info.
- **ga_hmvapp_addon 2.6.0** (#763): levelled output (`log_level`, default
  `warning`) instead of unconditional prints on every cycle.
- Gates: each change carries a build test or gate that fails without it
  (`fluent_bit_cursor_sync`, the timer LogLevelMax gate, CFG-20b, the
  `telemetry_profiles` self-test).

### Added — a declared hold for an add-on pin that is deliberately behind (#766)

The bake refuses an add-on pin behind the newest published image
(`GA_SOURCE_DRIFT_STRICT=1`). A deliberate older pin is now declared next to the
pin, `"hold": {"reason": "…", "until": "YYYY-MM-DD"}`, instead of switching the
check off for every add-on. A valid hold prints HOLD and is counted; a hold
without a reason, with a malformed or past date, or ending more than 30 days
ahead is invalid and the drift fails again. BOSv1.5.0 holds ga_manager at
0.239.0 and ga_default_addon at 2.1.1, until 2026-10-25.
Self-test `tests/gates/addon_pin_hold` (9 cases, wired into lint).

### Fixed — every path the component sync writes into the overlay is git-ignored (#765)

The bake refuses a dirty tree once the private CVE allowlist is placed (#742).
Five synced paths (ga-bootstrap, and the ga_heating and greenautarky_telemetry
components) were not ignored, so the first bake after #742 refused.

### Changed — NetBird client 0.71.4 → 0.80.0

Update to upstream 0.80.0 (current stable; pinned by commit SHA of the peeled
annotated tag). Brings upstream's security and reliability fixes from 0.72–0.80,
among them several for signal/relay reconnects and for peer state that reports
"connected" while the relay is down.

- Build flags unchanged (`-s -w -trimpath`, CGO off, GOARM=7). Added
  `GOTOOLCHAIN=local`: upstream go.mod carries a `toolchain` line since 0.73,
  and the binary must be built by buildroot's host-go, never by a downloaded
  one.
- Management is NetBird Cloud, which already serves 0.80.0 peers; nothing to
  change server-side.
- `/mnt/data/netbird/config.json` is shared by both RAUC slots. 0.80.0 adds five
  keys to it (`Name`, `RemoteJobsAllowed`, `SyncMessageVersion`,
  `LocalMetricsEnabled`, `LocalMetricsAddress`) and drops `LazyConnectionEnabled`.
  0.71.4 ignores the unknown keys (plain `encoding/json`) and reads the same
  WireGuard key, management URL and interface. A rollback to the other slot
  therefore keeps the peer identity. The round trip 0.71.4 → 0.80.0 → 0.71.4 →
  0.80.0 was run twice: through each version's own `profilemanager.ReadConfig`,
  and with the real armv7 daemons (`service run`) under qemu-user. 0.71.4 loads
  the file 0.80.0 wrote and leaves it byte-identical.
  `/var/lib/netbird` is tmpfs, so no other NetBird state crosses slots.
- Remote debug-bundle jobs are opt-in since 0.78 and stay off: GA does not use
  them.
- The CLI flags used by `netbird.service`, `ga-netbird-register` and the device
  tests (`service run --config --log-level --daemon-addr`,
  `up --management-url --setup-key`, `status`) are unchanged, as are the
  `NeedsLogin`, `Management:` and `NetBird IP:` status strings they parse.

### Fixed — every Go binary is rebuilt when buildroot's Go toolchain changes

Buildroot does not recompile a package when host-go changes. #710 moved buildroot
from go1.26.5 to go1.26.8, but the `update` bakes after it reused the build dirs
of netbird, os-agent and runc, so BOSv1.5.0-rc4 shipped those three built with
go1.26.5 next to seven built with go1.26.8. Every gate was green.

- `ga_build.sh` records the Go version that built the Go packages
  (`ga_output/.ga-go-toolchain`). On a reused tree (`update`, `partial`,
  `kernel`), a mismatch with buildroot's `GO_VERSION`, or no record at all,
  dircleans every enabled package that depends on host-go before the build. The
  first bake after this change therefore rebuilds all of them once (about three
  minutes on ga-builder).
- New build tests GOTC-01..03: buildroot's `GO_VERSION` (source), the build's
  host-go and the version embedded in every Go binary in `target/` must agree.
  Red on the BOSv1.5.0-rc4 rootfs (netbird, os-agent, runc at go1.26.5), green
  after the rebuild (10 of 10 at go1.26.8).
- Fixtures: `tests/ga_tests/build/go_toolchain/selftest.sh`, run in CI.

### Fixed — GA units order against the Supervisor unit the image ships

Nine directive lines in eight GA units named `hassio-supervisor.service`. The
image ships `hassos-supervisor.service`; systemd treats an ordering against a
unit that does not exist as a silent no-op, so none of them was ever in effect.
Three of them are orderings the code relies on and are now switched on, by
naming the real unit:

- `ga-supervisor-state-migrate.service` `Before=` — the Core image record is
  healed before the Supervisor reads it (the unit documents this as its race
  guard).
- `ga-update-hosts.service` `Before=` — the Supervisor's hosts file exists when
  the launcher creates the container (the launcher mounts it only if present).
- `ga-publish-services.service` `Before=` — add-ons read a value, not a gap.

Two more are switched on with no functional dependency, only order:
`telegraf.service` and `ga-telemetry-consent-refresh.service` `After=`.

Not switched on (the dead name is removed, behaviour is exactly as before):
`fluent-bit.service` and `fluent-bit-tier0.service` `After=`, and
`ga-telemetry-consent.service` `After=`/`Wants=` (both shippers are ordered after
it). Ordering a log stream after the Supervisor would hold it until the
Supervisor's whole start chain is through (Docker, time sync, the OTA endpoint
probe) and delay boot logs; that is an open decision, not a fix.

`systemd-analyze verify` over the assembled unit set finds no ordering cycle
(an injected one is reported, so the check can fail).

### Fixed — start-rate limits sit in `[Unit]`, where systemd reads them

`ga-ha-init.service`, `fluent-bit.service` and `telegraf.service` set
`StartLimitIntervalSec=` in `[Service]`, where systemd ignores it ("Unknown
key"); `StartLimitBurst=` is still honoured there, so the burst counted against
the 10 s default interval and was never reached. Moved to `[Unit]`, the limits
take effect as written: `ga-ha-init` stops retrying after 30 failed starts in
30 min, the two shippers after 10 starts in 5 min — until the next boot or a
manual start. Before, all three retried without limit. `lxd-agent.service`
(VM images) moves its compatible-spelling limit too, without behaviour change.

### Tests — `scripts/check-unit-refs.py`, a source lint in the required `gate-selftest`

Fails on any `After/Before/Wants/Requires/Requisite/BindsTo/PartOf/Upholds/
Conflicts/OnFailure/OnSuccess` (and `[Install]` `WantedBy/RequiredBy/UpheldBy/
Also`) that names a unit neither shipped in the tree, nor an `Alias=`, nor an
instance of a shipped template, nor in a short commented list of units systemd
and Buildroot packages provide; and on any `StartLimit*` key in `[Service]`.
Reads unit files and drop-ins; zero unit files is a failure. On the previous
master it reports the 9 references and 8 `StartLimit*` lines.
`tests/gates/unit_refs/selftest.sh` runs the live lint over 9 must-fail and 4
must-pass fixture trees (each must-fail names its reason) plus the empty-tree
case. TEL-BLD-06 asserted the consent unit's `After=hassio-supervisor` and
SVC-07/SVC-27 the update-hosts `Before=hassio-supervisor` — all three were green
on the no-op. TEL-BLD-06 now fails if any unit in the built rootfs names
`hassio-supervisor.service`; SVC-07 greps the real name; SVC-27 asks systemd for
the Supervisor's effective `After=` list on the device.

### Fixed — the always-on log stream carries the OS update host path

An OTA could be accepted by ga_manager, written to the host as a request file and
reported as successful while RAUC never installed anything — and the cloud could
not tell, because tier-0 (the only log stream on a device without telemetry
consent) carried ga_manager's side and nothing from the host. "The host did
nothing" and "the host logged nothing" looked the same.

`fluent-bit-tier0.service` now loads `fluent-bit-tier0-os.conf`, which includes
the component's `fluent-bit-tier0.conf` unchanged and adds, at every priority:
`ga-rauc-install.service`'s own output, and PID 1's lines for
`ga-rauc-install.service`, `ga-rauc-install.path` and `rauc.service` (started,
finished, failed, timed out — logged by systemd itself, so a unit match alone
never sees them, and a `.path` unit has no other lines). `rauc.service`'s own
output, including the `ga-release-floor` handler, already shipped and is not
duplicated. The lines carry versions, release labels, slots, byte counts and
download URLs without credentials — no personal data.

`tests/gates/tier0_ota_journal/selftest.sh` runs the real fluent-bit with the
live configs over a fixture journal: each OTA line ships exactly once, unrelated
units (and the 5-minute `ga-resolve-ota` timer) stay off the stream; the
pre-change config and an input without its `UNIT=` matches go red. The build
suite follows `@INCLUDE`, so CFG-42/43 still check the Loki output tier-0
actually uses (new CFG-42b).

### Changed — the OS version moves to 16.3.1.10

`buildroot-external/meta` `VERSION_SUFFIX` goes from `1.9` to `1.10`, so the
image, the RAUC bundle and `/etc/os-release` read `16.3.1.10` (first build:
BOSv1.5.0-rc2). Every 1.3.x and 1.4.x image shipped as `16.3.1.9`, so anything
that compares OS versions saw all of them as the same release. Image and bundle
names follow (`bos_ihost-16.3.1.10_prod_<ts>.img.xz`, `haos_ihost-16.3.1.10.raucb`),
and so does the OTA slot (`releases/16.3.1.10/<ga_release>/`).

### Fixed — "the newest image" is chosen by version, not by name

`scripts/create-release.sh` picked the image to package with `ls | sort | tail -1`.
A name sort puts `16.3.1.9` after `16.3.1.10`, and a build's `_provisioning`
image after its disk image, so it could package the wrong file. It now uses
`newest_bos_image` from the new `scripts/lib/os-version.sh` (numeric per field,
then build timestamp). `ga_build.sh` renames only the `haos_*` image of the
version in `meta`, not the first one `find` returns, and warns about any other.
Host gate: `tests/gates/os_version_order` feeds 16.3.1.9/16.3.1.10,
16.3.1.10/16.3.2 and 16.3.1.10/16.3.1.10 through each helper; a lexical, a float
and the old `sort | tail -1` variant each fail it.

### Fixed — the iHost boot script spends an attempt on a kernel that fails to load

`uboot-boot.ush`: when no slot's kernel could be loaded, the script reset both
attempt counters to 3 on every boot, so they never counted down. It now
stores the decremented counters and re-arms only once both slots are spent,
the same fix upstream HAOS made for ODROID-N2 (b704298a, #4832). Host gate:
`tests/gates/boot_slot_fallback` runs the live script's slot selection
across consecutive boots (7 cases; red on the pre-fix script).

### Security — Docker bridge-subnet firewall patch from upstream HAOS

`buildroot-external/patches/docker-engine/` carries upstream HAOS's Docker
engine patch "bridge: protect bridge subnet from direct external access in raw
PREROUTING" (HAOS #4605, refreshed for Docker 29.8.2 in #5056), byte-identical
to HAOS master. Docker drops packets addressed to a NAT bridge network's
subnet unless they arrive on that bridge, on loopback or on a configured
trusted interface. This is Docker-level hardening that complements the
Supervisor's gateway rule.

### Security — kernel 6.12.112 -> 6.12.115

The iHost kernel moves to 6.12.115 (same longterm stable branch, kernel.org
tarball; closes 77 tracked CVEs). No config change; GA kernel patches and the
HAOS ipv6 patch unchanged. `expected.env` declares 6.12.115. The DSGW-210
kernel (6.18.x) is a separate pin and is not touched.

### Security — kernel 6.12.103 -> 6.12.112

The iHost kernel moves to the 6.12.112 longterm stable release (kernel.org
tarball, nine point releases of stable fixes). The GA kernel patches
(0001..0005) and the HAOS ipv6 patch apply unchanged; `expected.env` declares
6.12.112 (OSI kernel check).

### Security — buildroot 2025.02.16 -> 2025.02.18 (HA fork, Docker 29.8.2)

The buildroot submodule moves from `31f3962adb` (2025.02.16) to `de21723663`
on home-assistant/buildroot `2025.02.x-haos`: buildroot 2025.02.18 plus
Docker 29.8.2 and containerd 2.3.6, the same pin upstream HAOS uses. It is a
fast-forward (271 commits). Package security updates in it include OpenSSL
3.5.7 -> 3.5.8, glibc 2.41-143 -> 2.41-161, curl 8.21.0 -> 8.22.0, expat
2.8.2 -> 2.8.4, wpa_supplicant 2.11 -> 2.12, Go 1.26.5 -> 1.26.8 (also the
toolchain for netbird, telegraf and os-agent), Docker 29.7.2 -> 29.8.2,
containerd 2.3.3 -> 2.3.6, and backported security fixes for OpenSSH 9.9p2,
busybox, sqlite, util-linux and libgcrypt. `expected.env` declares OpenSSL
3.5.8 (OSI-03).

### Changed — OTA downloads use the pinned mesh endpoint

`ga-rauc-install` now downloads every bundle with
`curl --resolve ota.greenautarky.com:443:<pin>`, where the pin is the endpoint
`ga-resolve-ota` wrote to `/run/ga-resolve-ota.active`. On the host, nsswitch
asks systemd-resolved before `/etc/hosts`, so the hosts entry alone did not
decide where the download connected. With no pin the installer runs the
resolver once; with still no mesh pin it refuses to download (exit 3) rather
than fall back to name resolution. TLS verification against the host name is
unchanged.

`ga-resolve-ota` now probes a known store object (`GA_OTA_PROBE_PATH`,
default `/ga-ota-health`) with `--fail` and TLS verification: a 403, a 404 or a
rejected certificate is not reachable. Candidates outside the mesh address
range are skipped and logged at error level, so a stale `/mnt/data` override
cannot pin one. `GA_OTA_IPS` lists the two mesh endpoints only. Nsswitch is
unchanged on purpose: reordering it would change resolution for every name on
the host. Host suite: `tests/ga_tests/ota_fetch` (21 checks); device checks
OTA-17..20, and OTA-12..16 now ask the store through the pin.

### Fixed — the SSH label principal is compared with the device's own identity, or refused

`ga-ssh-principal-label` compared the label ga_manager delivers with
`/mnt/data/ga-device-label` — a file nothing writes any more (its flasher stage
is retired; the add-on cannot write `/mnt/data`). On a fresh flash the label was
therefore accepted on shape alone (measured on a BOSv1.4.0-rc4 canary,
2026-10-06). It now also reads `device_id` from ga_manager's private
`ga-identity.json` under the pinned slug (the source the telemetry env-builders
and `ga-manage-ethernet` already use); every own source that exists must equal
the delivered label, and with no own source the label is refused, logged with
both paths. No lockout: a refusal leaves the principals file untouched, the
hardware-serial anchor stays, and `ga-ssh-principal-label.path` now also watches
`ga-identity.json`, so a label that arrived first is applied when the identity
lands. Gate: `tests/gates/ssh_principals/selftest.sh` (59 cases).

### Changed — control requests travel through ga_manager's data directory, not /share

Four host actions are started by a file ga_manager writes: an OS install
(`ga-rauc-install`), the Bluetooth driver and its mode (`ga-bluetooth-gate`),
the retirement of the flash-time Ethernet override (`ga-ethernet-retire`), and
the LTE standby default route (`ga-lte-standby-route`). The host now reads those
files only from ga_manager's own data directory, under the add-on's pinned slug:

    /mnt/data/supervisor/addons/data/99f1cad4_ga_manager/
      ga-rauc-install-request, ga-rauc-install-request.rc
      ga-bluetooth-enabled, ga-bluetooth-mode
      .ga_converged
      ga-lte-standby.json

The same names in `/mnt/data/supervisor/share` are no longer read — there is no
fallback. Only ga_manager mounts its data directory; `/share` is mounted into
every add-on that declares `share:rw`. The path is static (no `*_ga_manager`
glob), the same way `ga-ssh-principal-label` already reads it.

Each reader also refuses a file that is not a regular file (a symlink, a
directory): the OS install request is removed and not acted on, the Bluetooth
flag counts as absent, the Ethernet override is not retired, and an LTE verdict
that is not a regular file or carries no `usable` field withdraws the standby
route with a warning. `ga-ethernet-retire.service` now runs
`ga-manage-ethernet retire-if-converged`, which re-checks the marker and exits 0
when it refuses, so the unit still disarms its path watcher. The remote
Ethernet override and the identity fallback in `ga-manage-ethernet` read the
pinned directory too.

### Added — `ga-gm-host-release`: the host tells ga_manager which release it runs

ga_manager has to know which location a host reads (this image and later: its
data directory; older images: `/share`). At every boot, before the Supervisor
starts, and again when the add-on's data directory first appears,
`ga-gm-host-release` writes `/etc/ga-release` to `ga-host-release` in that
directory through `ga-share-publish` (a symlink at the target is replaced, not
followed). A label that is not a GA release is not written and the unit fails.

### Upgrade and version skew

- This image with a ga_manager older than the release that writes to `/data`:
  OS updates, the Bluetooth flag, the Ethernet retirement and the LTE standby
  route requested by that add-on are not acted on until ga_manager is updated.
- An older image with a newer ga_manager: ga_manager keeps writing to `/share`
  for it, chosen by the host's release.

### Tests

- `tests/ga_tests/host_control` (CI host-suites): drives each unit's real
  `ExecStart` in a bubblewrap sandbox — a request in `/share` is ignored, the
  same request in the data directory is acted on, symlinks and garbage are
  refused, and no path unit watches `/share`. Against the tree before this
  change 25 of 31 checks fail.
- `tests/ga_tests/host_control_device` (device lane, HCD-01..07): the pinned
  slug is the installed one, `ga-host-release` matches `/etc/ga-release`,
  nothing waits in `/share`, and Bluetooth, the LTE verdict and the converged
  marker are where this host reads them.
- `RAUC-05`, `CFG-49i/j` (build asserts) and `ETHF-06` follow the new path.
## BOSv1.5.0 — the SSH certificate plane and the USB host lock hold on devices updated over the air

A device that reaches a BOSv1.4.0+ image by an OTA update keeps two files its
first image wrote: the overlay `/root/.ssh/authorized_keys` (seeded only when
absent) and `/mnt/boot/cmdline.txt` (restored by the RAUC boot-slot hook). Both
are now enforced by files the update replaces, on every boot, with no
migration step.

### Changed — sshd reads the baked break-glass key first and refuses the pre-cut key

`post-build.d/87-ssh-cert-plane.sh` (BOSv1.4.0+ only) now also bakes:

- `AuthorizedKeysFile /usr/share/ga-ssh/authorized_keys /root/.ssh/authorized_keys`
  in `50-ga-cert-plane.conf` — the read-only break-glass file is read first, so
  break-glass works whatever the overlay holds; overlay entries stay valid.
- `RevokedKeys /etc/ssh/ga_revoked_keys`, installed from the committed
  `buildroot-ihost/board/sonoff/ihost/ssh-revoked-keys` (public keys only). It
  holds the pre-cut fleet-wide key; sshd refuses it in any authorized_keys
  file. The hook fails the build if the list lacks that key (pinned
  fingerprint), holds a non-key line, or lists the break-glass key.
- `sshd.service.d/zz-ga-cert-plane.conf`, which resets the unit's
  `ConditionFileNotEmpty` to the baked break-glass file.

The overlay file is not modified, so a fallback to an older slot keeps the
access that image was built with.

`ga-ssh-posture` judges the EFFECTIVE sshd configuration (first value wins,
`Include`s in place, `Match` blocks excluded): `ca` needs a trusted CA and the
pre-cut key either absent from every `AuthorizedKeysFile` or listed by
`RevokedKeys`. An `AuthorizedKeysCommand` or an unreadable revocation list
reads `shared`. The `GA_SSHD_CONFIG_DIR` and `GA_AUTHORIZED_KEYS` test
overrides are gone (`GA_SSH_ROOT_HOME` replaces the latter).

### Changed — the USB host lock is appended by boot.scr

`uboot-boot.ush` appends `usbcore.authorized_default=0` after `${cmdline}` for
both slots (set after `haos-config.txt` is imported). The kernel keeps the last
value, so a device `cmdline.txt` without the flag, or with `=1`, still boots
with the host port closed. The allowlist (`/usr/share/ga-usb-allowlist` +
`80-ga-usb-authorize.rules`) is unchanged. `boot.scr` lives on the shared boot
partition, so a fallback slot boots with the lock as well.

### Gates

- Build: new `SSH-10` (first `AuthorizedKeysFile` is the baked file, the
  revocation list holds the pre-cut key and not break-glass, unit condition
  names the same file).
- `tests/gates/ssh_cert_plane/sshd_dryrun.sh` now models an OTA-updated
  overlay (pre-cut seed, no break-glass): break-glass accepted from the baked
  file, a listed key refused by reason `revoked by file`, `sshd -T` values,
  posture `ca` with a no-`RevokedKeys` control reading `shared`, and no
  revocation-list parse errors in the sshd log.
- `tests/gates/ssh_cert_plane/selftest.sh`: `SSH-10` both ways; the hook
  refuses a broken revocation list.
- `tests/gates/ssh_posture/selftest.sh`: effective-config cases both ways.
- New `tests/gates/ota_usb_lock/selftest.sh`: the live `rauc-hook` on a
  pre-lock `/mnt/boot`, then the kernel command line evaluated from the live
  boot script (CI: lint workflow).
- Device: `SSH-D-24` redefined (sshd reads the baked break-glass file first),
  new `SSH-D-27/28/29`, new `HW-08a3` (`/proc/cmdline`); `SSH-D-06` is
  shared-plane only. These are meant for OTA-updated canaries as well as
  clean flashes.

---

## BOSv1.5.0 — OS updates refuse a bundle older than the running GA release

### Added — a release floor for every OS install, enforced on the device

Every bundle now carries the GA release of the rootfs inside it in its
manifest (`[meta.ga] release=BOSv1.4.0-rc2`, taken from the same
`/etc/ga-release` that ships in the bundle). The image declares a RAUC system
`pre-install` handler, `/usr/lib/rauc/ga-release-floor`, which runs from the
*running* rootfs for every install path (Supervisor, `ga-rauc-install`, a
manual `rauc install`) after the signature check and before any slot is
written. It refuses a bundle whose release is older than `/etc/ga-release`,
and a bundle that carries no release at all (everything built before this
change). Equal and newer install as before.

Order: `BOSvX.Y.Z-devN < BOSvX.Y.Z-rcN < BOSvX.Y.Z`, numeric per field — a
final release sorts after its candidates, which `sort -V` gets wrong. The HAOS
version cannot serve here: it has been `16.3.1.9` for every bundle since
BOSv1.2.15.

An operator can install one older bundle on purpose, as root at a terminal on
the device: `ga-rauc-install-older <bundle.raucb>`. It asks for the bundle's
release to be typed back and leaves a one-shot token in a root-only directory
under `/run`, bound to that release and valid for 15 minutes. There is no
other override; the fleet dispatch path cannot carry one.

`ga-rauc-install` now accepts only `BOSvX.Y.Z` or `BOSvX.Y.Z-rcN` as a
release label (or none, for the version-only slot) and refuses anything else
instead of silently falling back to the version-only slot.

### Transition and rollback

- The first bundle with the release installs on every current device: their
  images have no handler, and RAUC (1.13 in every image since 2025-07)
  ignores `meta.*` groups it has no use for.
- From then on a device accepts the same or a newer release only. **Going
  back to an older release through the fleet (`rollback.yml`) is refused on
  such a device** — roll forward with a new, higher release, switch back to
  the other slot (`rauc status mark-active other`), or install per device with
  `ga-rauc-install-older`. See `docs/RAUC-SLOTS.md`.
- Release labels must only grow: a bake that reuses an older label produces a
  bundle every device above it refuses.

### Tests

`tests/gates/rauc_release_floor/selftest.sh` (78 checks, CI): handler verdicts
against manifests rendered from the live template, under the host shell and
busybox; the override in every shape it must refuse and the one it must honour;
build gate RFLOOR-01/02 over fixture outputs; the `ga-rauc-install` label.
`rauc_e2e.sh` (CI): the live handler behind a real `rauc service` — refused
installs abort before a slot is written, a handler-less system installs a
release-carrying bundle, and a real RAUC loads the live `system.conf`.

## BOSv1.5.0 — ADR-0019 step 2: the SSH certificate plane (BOSv1.4.0+ only)

### Added — a BOSv1.4.0+ image trusts an offline user CA instead of a shared key

Selected by the image's release marker alone: **below BOSv1.4.0 nothing
changes** (no CA directive, no principals, the shared plane exactly as rc47
shipped it), even if CA keys are present in the build's secrets mount.

At or above the cut, `post-build.d/87-ssh-cert-plane.sh` reads two PUBLIC keys
from the read-only secrets mount (`${GA_SECRETS_DIR}/ssh/ga_user_ca.pub`, 1–2
lines — one per hardware token — and `ga_breakglass.pub`, exactly one) and
bakes: the CA public key, `sshd_config.d/50-ga-cert-plane.conf`
(`TrustedUserCAKeys` + `AuthorizedPrincipalsFile /etc/ssh/principals/%u`), and
an `authorized_keys` holding only the break-glass key. `sshd_config` now
`Include`s `sshd_config.d/*.conf` first. A missing, placeholder, duplicated or
unparseable key fails the build — in the preflight (`ga_build.sh`, seconds) and
again in the hook.

Principals: `ga-sshd-prepare` writes the hardware serial as the anchor (never
`/etc/machine-id`); `ga-ssh-principal-label` (path unit on ga_manager's own
data directory, pinned slug:
`/mnt/data/supervisor/addons/data/99f1cad4_ga_manager/ga-ssh-principal-label`)
applies the fleet label `KIB-SON-XXXXXXXX` written by ga_manager's REST-only
`ssh-principals-write` worker (ga_manager ≥ 0.217.0); `ga-ssh-principals`
validates both and rebuilds the file atomically. The principals bind mount is *wanted*, not required: if it
fails, sshd still starts for break-glass. `ga-enroll` publishes the host public
key in the enrol-state bridge (certificate plane only) for the fleet-manager
host-key register.

Label hardening (before the first BOSv1.4.0 rc): the principals label is read
from ga_manager's own data directory and must match this device. The host
requires a regular file (no symlink), reads at most 32 bytes, validates the
shape, and — when `/mnt/data/ga-device-label` exists — requires the label to
equal it (without that file it accepts a shape-valid label and logs why).
Refused values are logged by length only, never echoed. The oneshot has a
`TimeoutStartSec`. The `/share/ga-ssh-principal-label` path is no longer read.

Ops: `scripts/ops/ga-sign-ssh-cert.sh` (YubiKey PIV via PKCS#11; file CAs only
for tests; label + anchor principals; ≤24 h; ledger + fleet-manager mirror) and
`scripts/ops/ga-ssh-cert-plane-verify.sh` (the login matrix against a device).

Gates: `SSH-05/06` read the drop-ins sshd actually includes; new `SSH-09`
(exactly one static key, principals plumbing present). Self-tests:
`tests/gates/ssh_principals`, `tests/gates/ssh_cert_plane/selftest.sh` (the
hook, both ways, through the live build gate) and
`tests/gates/ssh_cert_plane/sshd_dryrun.sh` (a real sshd with throwaway CAs:
accept/refuse asserted by the reason sshd logs). Device: `SSH-D-19..26`.

---
## BOSv1.5.0 — Core 2026.8.2 from the GA armv7 build (planned BOSv1.3.0-rc53)

### Changed — Core moves from the frozen upstream armv7 image to the GA armv7 build

Upstream stopped building Home Assistant Core for armv7 in late 2025; the
fleet's stock image stayed at 2025.11.3. Core now comes from
`ghcr.io/greenautarky/home-assistant-armv7` (greenautarky/ga-core-armv7),
unmodified upstream source built for armv7, pinned at `2026.8.2`.

- `version.yaml` `homeassistant_core` 2025.11.3 → 2026.8.2; `expected.env` regenerated.
- `hassio.mk` refuses, at configure time: the upstream Core image, a Core tag
  older than 2026, an image without `io.hass.version`/`io.hass.machine` or the
  s6 `/init` entrypoint (`check-core-image.sh`, fixtures in
  `tests/gates/core_image/`), and a channel Core that differs from the
  `version.yaml` pin.
- The bake seeds the Core image into `updater.json`, so a fresh device's
  Supervisor names the right image before it has read the channel.
- Build tests: REG-02/VER-05/XVER-03 expect the GA image, BLD-CORE-FLOOR
  refuses pre-2026 tags, VER-07/VER-11 find the Core tar by name + tag (the
  old glob never matched the GA name and skipped). On-device OB-01/OB-02 follow.

rc53 is a **dev-channel canary image**: the defconfig switches to
`BR2_PACKAGE_HASSIO_CHANNEL_DEV`, and the bake reads haos-version `dev.json`
(beta plus Core 2026.8.2 and Supervisor 2025.11.5.4, whose default Core image
follows the channel). No fleet device polls dev; `beta.json` is unchanged.
Switching this line back to beta is a separate change once 2026.x is proven
and promoted.

## BOSv1.5.0 — rides in the next rc after rc29

### Fixed — a cut-off weekly digest no longer reaches the team as if complete

`scripts/ops/weekly_digest.py` returned whatever text the model sent, without
checking why it stopped. An answer cut at the token limit (HTML ending mid-list)
or a refusal (no text) was posted to Odoo chatter and the run exited 0. It now
treats any stop other than a normal end, and any empty answer, as a failure, so
the existing fallback posts the raw PR list with a WARN line. The token cap goes
from 1800 to 16000 so a normal week does not hit it. `release.sh` commit
trailers name the current model. Test: `scripts/ops/test_weekly_digest.py`.

### Added — the device declares its fleet environment on enrolment (ADR-0027 D4)

Two fleet-managers now run on the services host, production and staging, one
port apart. Which one a device belongs to is provisioned data: `GA_FLEET_ENV`
in `ga-services.conf` (normally in the `/mnt/data` override, next to the
staging port). **Absent means production**, so the baked file does not set it.

`ga-enroll` resolves it and sends `fleet_env` in the `/api/enroll` payload and
in the `/share` enrol-state bridge (next to `ga_env`, the build mode — a
different fact). The fleet-manager accepts the field since 0.125.0, compares it
with its own environment, badges or refuses a misrouted device, and never
releases one. A value that is neither `prod` nor `staging` is refused on the
device, before any request — a typo in the override must not quietly enrol a
device into the wrong fleet.

Tests: `tests/ga_tests/enroll_env/test.sh` (host-side, CI) drives the real
script with a stub `curl` and asserts the payload, the bridge and the refusal;
red-proven against the pre-field script. `CFG-53` checks the shipped script on
the device.

---

## 16.3.1.2 (V1.2-clean) — in flight, 2026-06-24 (edge-buffered telemetry + iHost LED bake)

Telemetry-survivability session (PRs #100–#108 on master; the telegraf 1.38
revert PR #109 is the companion fix). Pairs with ga_manager 0.50→0.53,
fleet-manager `influx_creds` autopush, and ga-bootstrap 1.2.8. See
[ADR-0001 / ADR-0002] and the
[session note](https://github.com/greenautarky/ga-ihost-docs) for the full
write-up.

### Added — host-firewall control plane (prepared, DEFAULT OFF) (Odoo #581 / #225)

A boot-time nftables gate that can keep blocked services off the customer LAN
while the NetBird mesh + loopback stay reachable — **prepared, default OFF,
inert until enabled.** Pairs with ga_manager 0.94.0 (`firewall` config option →
`/share` markers) and fleet-manager 0.71.0 (status surfacing).

- `usr/libexec/ga-firewall-gate` + `ga-firewall.service` (enabled via the
  multi-user wants symlink), modelled on the `ga-bluetooth-gate` marker pattern.
  Enable sources: the fleet marker `/mnt/data/supervisor/share/ga-firewall-enabled`
  (+ `ga-firewall-policy.json`) or the manual `/mnt/boot/ga-firewall`. **With
  neither present the table is flushed → every port stays exposed as before.**
- `BR2_PACKAGE_NFTABLES=y` (both iHost defconfigs) ships the `nft` CLI for the
  atomic `nft -f` ruleset load. Adds the tool without changing behavior.
- Two-chain ruleset: `input` filters HOST services (dropbear SSH :22222);
  `forward` filters DNAT'd published container ports (HA Core :8123,
  ga_manager :8099, observer :4357, Mosquitto :1883, InfluxDB :8086) — an
  input-only filter would silently miss the container ports.
- **Fail-safe by design:** `policy accept` (targeted-deny — only services set
  `false` in the policy get a drop); loopback + `wt0`/`tailscale0` mesh accepted
  FIRST in every chain as a hard invariant (never lock out the recovery path,
  even if the policy blocks everything); `nft -f` failure deletes the table
  (fail-open). Verified locally against nftables v1.1.3 + a sandbox logic run.
- On-device test suite `tests/ga_tests/firewall/test.sh` (control-plane always;
  ruleset-generation opt-in via `GA_FW_ENFORCE_TEST=1` on a BENCH device;
  reachability permutations documented as E2E). The hardening flip (block SSH +
  observer from the LAN) is then a per-device config change, not a code change.

### Added — edge-buffered telemetry (signal survives outage + reboot) (#100)

On-device telegraf now disk-buffers metrics so a network or InfluxDB outage —
or a reboot — no longer drops the signal.

- **Disk store-and-forward** — `buffer_strategy = "disk_write_through"` with an
  on-`/mnt/data` buffer directory (ext4 persistent partition, survives the
  ZRAM `/var` wipe across reboot). Native to telegraf since 1.35.
- **SD-friendly flush** — 300 s flush interval to keep eMMC/SD write
  amplification low while still bounding worst-case data loss.
- **`inputs.temp`** — adds CPU/SoC temperature to the metric set.
- **`inputs.file` signal file-drop** — telegraf tails the ga_manager
  network-signal file drop (RSSI / link state), so radio health rides the same
  buffered pipeline. Pairs with ga_manager 0.51.0 (#102).

### Added — per-device InfluxDB write credential (ADR-0002) (#103, #106)

Closes the
[InfluxDB write-password gap](https://github.com/greenautarky/ga-ihost-docs)
(the shared `device_writer` password was never provisioned by the OS or the
flasher and was lost on every telegraf restart → 401 → dropped metrics).

- `telegraf.service` `ExecStartPre` now **reads the fleet-delivered per-device
  write credential** (`dev_<KIB-SON>`, identity-derived per ADR-0002) and
  exports it into the telegraf runtime env, so the write user survives
  restart/reboot.
- **`skip_database_creation = true`** — the per-device user is write-only and
  cannot create the database; this stops telegraf from erroring on the DDL it
  isn't authorised to run.
- CFG-29 build test switched to `grep -qF` for the literal `${INFLUX_USER}`
  needle (BRE choked on `${}`) (#104).

### Changed — baked addon / component pins

- **ga_manager → 0.53.0** (#107) — iHost LED state driver (also picks up
  0.50–0.52: influx-creds-write, signal file-drop, edge-telemetry support).
- **greenautarky-onboarding → 1.0.4** (#108) — customer-facing LED on/off
  endpoint (`GALedConfigView`), so the customer can disable the iHost status
  LED.
- **ga-bootstrap 1.2.8** — released this session (force `protected=false` /
  docker_api self-heal; see ga-bootstrap CHANGELOG).

### Fixed — telegraf pinned back to 1.38.0 (Go toolchain gap) (#109)

The 1.38→1.39 bump (#101) does not build: telegraf 1.38.4 / 1.39.x set
`go 1.26.0` in `go.mod`, but the buildroot host Go is 1.25.7 with
`GOTOOLCHAIN=local`, so the go-mod vendor stage fails at `.stamp_downloaded`
(`requires go >= 1.26.0`). 1.38.0 keeps `go 1.25.7`, builds, and still has the
`disk_write_through` buffer (since 1.35) — the revert loses nothing. Added a
`telegraf.mk` guard note: **do not bump to ≥ 1.38.4 until buildroot Go ≥ 1.26.0**.

---

## 16.3.1.2 (V1.2-clean) — in flight, 2026-05-28 ninth update

### Changed — ga-ha-init sheds watchdog + weather (ownership moved/dropped)

Pairs with ga_manager 0.23.0 (converge now owns the on-device provisioning
steps). `ga-ha-init` now owns only DNS-off + timezone + auto_update.

- **Watchdog loop removed** — it always no-op'd: `ga-ha-init` runs at
  boot+~85s, *before* ga_manager's converge installs the addons, so there was
  nothing to set the flag on (the long-standing HA-INIT-D-09 skip). Watchdog
  is now enforced by ga_manager converge step 8 (after the addons exist) and
  verified by the `addon.options_drift` healthcheck.
- **Weather/location block removed (dropped, not migrated)** — the
  `ha core options '{"location":…}'` call always failed here (needs the HA
  owner account, created later by converge), a guaranteed WARN no-op. The
  customer sets their real location in the onboarding wizard, so a generic
  Berlin fleet-default is low-value and not worth a fragile Core write.
- Build test HA-INIT-02 needles trimmed to what ga-ha-init still owns
  (`ha dns options`, `fallback=false`, `Europe/Berlin`, `auto_update`);
  device HA-INIT-D-09 reframed as an END-state check (ga_manager fills it in).
  Verified live KIB-SON-31: ha_init 10/0/1, emmc_erase 7/0/0.

---

## 16.3.1.2 (V1.2-clean) — in flight, 2026-05-28 eighth update

Provisioning-gap cleanup, following a full survey of ga-flasher-py stages
vs. what the V1.2-clean OS + ga_manager actually do
(`ga-ihost-docs/PROVISIONING-SELF-MIGRATION.md`).

### Removed — redundant `ga-emmc-erase` (single-source-of-truth)

`ga-emmc-erase{,.service}` + its `multi-user.target.wants` symlink deleted.
It duplicated `ga-bootstrap-disk`, which already does the eMMC wipe ~1s
earlier (sysinit, pre-Supervisor) with **3 guards** (iHost device-tree +
`mmcblk0boot0` present + root-on-`mmcblk2`) vs the duplicate's 1, and writes
the same `/mnt/data/.ga_emmc_erased` marker. Live evidence (KIB-SON-31,
2026-05-27): ga-bootstrap-disk won the marker every boot; ga-emmc-erase
detected it and idempotent-exited — harmless but pure redundancy.

### Changed — eMMC tests now cover ga-bootstrap-disk's erase LOGIC (closes a gap)

- Build EMMC-ERASE-01..05 repointed at `ga-bootstrap-disk`: script present,
  **all 3 erase guards**, marker, **blkdiscard + dd zero-fill fallback**,
  sysinit enablement. Previously only GAOS-05/06 (unit exists/enabled) —
  the erase *logic* (guards/wipe method) had no build test at all.
- Device `emmc_erase/` D-01..03 repointed at ga-bootstrap-disk; the wipe-truth
  tests (marker + 64 KiB-zeros md5) unchanged. Verified live KIB-SON-31: 7/7.

Build #8 reflash: the timer-based fix WORKS — host tz auto-corrected to
`Europe/Berlin (CEST)` unattended at boot+240s, no manual intervention.
But the `ga-ha-init-tz-reapply.service` reported `failed` because its
own self-confirmation mis-read the tz. Functional success, cosmetic
failure-state. Fixed.

### Fixed — tz self-check readlink resolution (2-hop symlink + posix subdir)

`/etc/localtime` is a 2-hop symlink on this image:
`/etc/localtime → /mnt/overlay/etc/localtime → /usr/share/zoneinfo/posix/<TZ>`.
The scripts used `readlink /etc/localtime | sed 's|.*/zoneinfo/||'` which:
1. stopped at the intermediate `/mnt/overlay/etc/localtime` (no
   "zoneinfo" substring) — so the value never matched, and
2. even with `readlink -f`, the canonical path goes through a `posix/`
   subdir (`…/zoneinfo/posix/Europe/Berlin`), so a plain zoneinfo-strip
   yields `posix/Europe/Berlin` ≠ `Europe/Berlin`.

Result: ga-ha-init-tz-reapply applied the tz correctly (`timedatectl`
confirmed CEST) but its confirmation step read `/mnt/overlay/etc/
localtime`, logged a WARNING and `exit 1` → systemd marked the unit
`failed`.

Fix: both ga-ha-init and ga-ha-init-tz-reapply now resolve with
`readlink -f … | sed -E 's#.*/zoneinfo/(posix/|right/)?##'`, handling
the 2-hop chain AND the optional `posix/`/`right/` zoneinfo subdir.
Verified live: all three path forms (`posix/Europe/Berlin`,
`Europe/Berlin`, `UTC`) extract correctly.

---

## 16.3.1.2 (V1.2-clean) — in flight, 2026-05-28 sixth update

Build #7 reflash KIB-SON-31 (checked next morning, device up overnight)
still showed `Time zone: UTC` — and `journalctl -t ga-ha-init-late` had
NO entries. The update-5 forked-child workaround never ran.

### Fixed — late tz re-apply via dedicated timer (real fix, take 3)

Root cause of the update-5 failure: `ga-ha-init.service` is
`Type=oneshot` with the default `KillMode=control-group`. When the main
script exits, systemd tears down the unit's entire cgroup — killing the
backgrounded `sleep 180` child before it could re-apply. The parent
logged "forked late-tz-reapply…" at boot but the child was reaped
immediately. A forked sleeper can NEVER survive a oneshot unit.

**Fix**: move the late re-apply into its OWN unit so it gets its own
cgroup:
- `/usr/libexec/ga-ha-init-tz-reapply` — idempotent script: if host tz
  != Europe/Berlin, run `timedatectl set-timezone Europe/Berlin` and
  confirm. No-op if already correct.
- `ga-ha-init-tz-reapply.service` (Type=oneshot) — runs that script.
- `ga-ha-init-tz-reapply.timer` (`OnBootSec=240s`, `AccuracySec=10s`) —
  fires once per boot, comfortably past Supervisor's host-sync revert
  at ~boot+120s. Enabled via `timers.target.wants` symlink.

ga-ha-init itself keeps its early dual-call (Supervisor API +
timedatectl) for the t~85s baseline; the timer is the safety net that
wins the final write. Verified live KIB-SON-31: tz was stuck UTC
overnight, manual `timedatectl set-timezone Europe/Berlin` set CEST and
held — which is exactly what the timer service runs.

New tests:
- Build: HA-INIT-07 (script present), HA-INIT-08 (timer OnBootSec>=180s),
  HA-INIT-09 (timer enabled + service present).
- Device: HA-INIT-D-08 now skip-aware (SKIP if uptime<270s, since the
  timer fires at 240s), HA-INIT-D-08b (timer loaded/scheduled).

**Long-term fix still tracked** (todo_v12_bake_followups item #7):
pre-seed `/mnt/overlay/etc/localtime → Berlin` so Supervisor's cached
startup snapshot is Berlin and the revert no-ops — would let us drop
the timer entirely.

---

## 16.3.1.2 (V1.2-clean) — in flight, 2026-05-27 fifth update

Build #6 reflash KIB-SON-31 still failed HA-INIT-D-08 despite the dual-call
fix from update 4. Root-caused live: Supervisor itself reverts the host
tz at boot+~120s during its `host.control` startup sync. Even though
config.json already records `Europe/Berlin` (our API call persisted), the
sync apparently uses a cached snapshot taken at Supervisor dbus-init
time (t~80s, BEFORE ga-ha-init runs).

### Fixed — defensive late re-apply against Supervisor host-sync revert

Workaround: ga-ha-init's tz block now forks a child that sleeps 180s
(safely past Supervisor's host-sync at ~120s), then re-runs
`timedatectl set-timezone Europe/Berlin` if the host tz has drifted.
Verified live KIB-SON-31 at boot+8min: re-apply sets CEST, holds (no
further Supervisor sync after the boot one). Idempotent if already Berlin.

The parent process exits normally so systemd doesn't wait. Child logs
via `logger -t ga-ha-init-late` so the re-apply is visible in journalctl.

**Long-term fix (deferred to tomorrow)**: pre-seed
`/mnt/overlay/etc/localtime → /usr/share/zoneinfo/Europe/Berlin` in the
rootfs build (post-build.d hook), so Supervisor's cached startup snapshot
IS Berlin from the start and the revert becomes a no-op. Tracked in
`todo_v12_bake_followups_2026_05_27.md` item #7.

---

## 16.3.1.2 (V1.2-clean) — in flight, 2026-05-27 fourth update

Build #5 flashed + retested KIB-SON-31. New HA-INIT-D-08 result: still
FAIL but with a different root cause than update 3. Investigated live;
the API-only fix is necessary but not sufficient. Final fix below.

### Fixed — ga-ha-init timezone needs DUAL call (real bug, take 2)

Update 3 switched ga-ha-init from `timedatectl set-timezone` →
`ha supervisor options --timezone`. The API call succeeds, Supervisor's
recorded tz becomes `Europe/Berlin`, but on a fresh boot Supervisor
DOES NOT propagate that to systemd-timedated for several minutes —
its info-API fields read `null` during this startup window. Result:
host stays `UTC` even though Supervisor's intent is correct.

Observed Build #5 KIB-SON-31 (FQDN kibu-140-131):
- t=80s: ga-ha-init runs API call → "OK"
- t=5min: `ha supervisor info | jq .timezone` = `Europe/Berlin`,
  `timedatectl status` = `UTC`
- t=20min: same — Supervisor never auto-syncs to host without a kick

**Fix**: call BOTH in order:
1. `ha supervisor options --timezone Europe/Berlin` — sets Supervisor's
   recorded intent (required so Supervisor doesn't revert host later).
2. `timedatectl set-timezone Europe/Berlin` — sets the host immediately
   (required because Supervisor won't sync host for several minutes).

Order matters — API first so Supervisor's intent is `Berlin` BEFORE we
mutate the host; otherwise Supervisor's next sync wins. Verified live
on KIB-SON-31 between Build #5 and Build #6.

HA-INIT-02b restructured to assert BOTH calls are present (single-call
of either form is a regression).

---

## 16.3.1.2 (V1.2-clean) — in flight, 2026-05-27 third update

Post-flash device-test fallout from the second update. Build #3 flashed
KIB-SON-31 cleanly and proved NetBird auto-reg unattended (7s from
`Starting` → `Connected`), but the 37-test device suite turned up one real
bug + four test-calibration issues. Fixed all five; verified on the live
device before rebuild.

### Fixed — ga-ha-init timezone silent no-op (REAL bug)

- `ga-ha-init` was setting tz via `timedatectl set-timezone Europe/Berlin`.
  The call returned 0 and the journal said "Changed time zone to Europe/
  Berlin (CEST)" — but ~90s later Supervisor re-synced the host tz from
  ITS OWN in-memory state and reverted (observed live KIB-SON-31 first
  boot 2026-05-27: 18:28:55 set → 18:30:19 reverted to UTC). End state
  was `Time zone: UTC` despite ga-ha-init "succeeding".
- **Fix**: switch to `ha supervisor options --timezone Europe/Berlin` —
  same pattern as the `auto_update` fix in update 2. Supervisor accepts
  it as authoritative, propagates to the host, and the change sticks.
- Verified live on KIB-SON-31 with the patched script before bake: tz
  state went `Europe/Luxembourg` → `Europe/Berlin` and held.
- New build test **HA-INIT-02b** asserts the script uses the API path
  AND does NOT call `timedatectl set-timezone` (catches regression).

### Fixed — device test calibration (4 tests)

These were test bugs, not bake bugs. Stock V1.2-clean image behaviour was
correct; the tests had wrong expectations.

- **HA-INIT-D-09** (`addon watchdog`): script's watchdog loop runs at
  t~80s, BEFORE ga_manager step 5 installs addons (`version_installed:
  null` for all 4 GA addons during this window). Test now `SKIP`s when 0
  truly-installed addons present; ga_manager step 8 late re-apply owns
  the steady-state assertion. Tracked: `todo_v12_bake_followups_2026_05_27`
  item #1 (DNS/watchdog dedup).
- **HA-INIT-D-10** (`marker short-circuit`): grep pattern `'marker
  present'` didn't match script's actual comment `'Marker short-circuit'`.
  Loosened the regex to match either phrasing.
- **EMMC-ERASE-D-05** (`marker SHAPE`): on stock images,
  `ga-bootstrap-disk.service` writes the marker ~1s before
  `ga-emmc-erase.service` runs (= the redundancy in todo_v12_… item #2);
  our service correctly detects the marker and idempotent-exits, so the
  marker reads `"erased by ga-bootstrap-disk"` not `method=blkdiscard`.
  Test now accepts either format (both producers leave the eMMC zeroed,
  D-06 is the wipe-truth test).
- **EMMC-ERASE-D-06** (`mmcblk0 first 64 KiB md5`): test had three
  hardcoded zero-md5 candidates, none of them the actual md5 of 64 KiB
  of zeros (`fcd6bcb56c1689fcef28b57c22475bad`, verified live on device
  via `head -c 65536 /dev/zero | md5sum`).
- **SSH-D-13** (`port 22222 banner exchange`): used `nc` which BusyBox
  iHost doesn't have (no `bash`-`/dev/tcp` or `ssh-keyscan` either).
  Dropped — the test runner's own SSH connection (used to push and
  invoke this script) is already proof the banner half works
  end-to-end. D-09 + D-11 + D-12 cover service state.

### Test verification

Re-ran the full 4-suite device test on the live KIB-SON-31 (with
the patched test files + the live-applied tz fix) before rebuild:

```
Suite               Pass  Fail  Skip
netbird_reg            7     0     0
ha_init                9     0     1   (D-09 skipped — addons not installed)
emmc_erase             7     0     0
ssh_access            12     0     0
TOTAL                 35     0     1   (ALL PASS, 36 tests)
```

Build #4 will re-prove the tz fix from a cold-boot perspective.

---

## 16.3.1.2 (V1.2-clean) — in flight, 2026-05-27 second update

Second sweep today: bake more of the ga-flasher-py provisioning chain into the
OS image so fresh-flashed devices come up self-sufficient. Pairs with the
morning's SSH bake.

### Added — NetBird auto-registration on first boot (stage 40 → baked)

- `secrets/netbird-setup-key.txt` (gitignored) → injected into rootfs at
  `/usr/share/ga-netbird/setup-key` (mode 0600) by new post-build hook
  `buildroot-ihost/board/sonoff/ihost/post-build.d/88-netbird-setup-key.sh`.
- New first-boot service `ga-netbird-register.service` runs
  `/usr/libexec/ga-netbird-register` after netbird.service comes up. Calls
  `netbird up --setup-key …` once; idempotent (skips when daemon is already
  past NeedsLogin). `Restart=on-failure` covers the case where first boot
  comes up before WiFi associates.
- `ConditionPathExists=/usr/share/ga-netbird/setup-key` guard means the
  unit cleanly no-ops on devices built without the key (build still
  succeeds, just devices need manual `netbird up` later).
- **Replaces ga-flasher-py stage 40** for the fleet-default path. Stage 40
  can be deleted once we've validated on a few canaries.

### Added — `ga-ha-init`: HA fleet-default configuration on first boot (stage 69 most + 92)

New `/usr/libexec/ga-ha-init` (run via `ga-ha-init.service`) applies the
fleet-wide deterministic parts of HA configuration on first boot, gated
by an idempotency marker at `/share/.ga-ha-init-applied`:

- **DNS**: `fallback=false`, explicit servers `1.1.1.1` + `1.0.0.1` —
  prevents the DoT-on-RFC1918-PTR 180% CPU spike on captive WiFi.
- **Addon watchdog**: enabled for installed GA addons (`ga_manager`,
  `ga_zigbee2mqtt`, `ga_mosquitto`, …) — auto-restart on crash.
- **Timezone**: `Europe/Berlin`. Operator override at runtime persists
  via the `/etc/localtime` bind mount.
- **Weather location**: Met.no, Berlin (52.5200, 13.4050). UI override
  always wins.
- **`updater.json`**: `auto_update=false` — fleet OTA is operator-driven
  via push-ota.sh + RAUC, never automatic. Prevents incidents like
  `incident_ga1_hang_2026_05_06.md`.

**Replaces** the fleet-wide deterministic parts of `ga-flasher-py` stages
69 + 92. The per-device parts of stage 69 (admin password) stay in the
provisioner because they're per-device by definition.

### Added — `ga-emmc-erase`: forced SD-only boot (stage 35 → baked)

New `/usr/libexec/ga-emmc-erase` (run via `ga-emmc-erase.service` BEFORE
`hassos-supervisor.service` to avoid I/O contention) wipes the eMMC on
first boot. Forces the iHost to always boot from SD on subsequent
power-cycles (the bootrom can intermittently chain to eMMC factory firmware
when SD has a transient I/O glitch).

Safety:

- Refuses to run if root is NOT on `mmcblk2` (SD) — prevents bricking
  a device that's somehow booted off eMMC.
- `blkdiscard` first (fast hardware TRIM); falls back to `dd` zero-fill
  of the first 16 MiB if blkdiscard fails (corrupts partition tables,
  same effect).
- Idempotency marker `/mnt/data/.ga_emmc_erased` with method + epoch +
  device — one-shot per device lifetime.

**Replaces ga-flasher-py stage 35.**

### Removed (still need a ga-flasher-py PR to drop the stages)

These stages are now redundant — the responsible feature lives elsewhere.
Tracking removal as a follow-up PR to ga-flasher-py (not in this commit
since it touches a different repo):

- **Stage 91 (reset-onboarding)** — redundant with `ga_manager` converge
  step 9 ("Arm the onboarding wizard — only if HA onboarding is still
  pending"). The custom_component `greenautarky_onboarding` is already
  baked into the OS overlay; ga_manager re-arms on every converge.
- **Stage 62 (update-zigbee-dongle)** — redundant with `ga_manager`
  converge step 5 (tiered pre-check shipped today as 0.22.3). Wins via
  Tier-0 MQTT bridge/info read = zero outage on devices already at
  baseline firmware.
- **Stage 45 (setup-wifi)** — was a TODO stub; the `GreenAutarky-Install`
  install/factory WiFi fallback is baked via `ga-overlay-init`. Customer
  home-WiFi mechanism is a separate design problem (`/share/customer-wifi.*`?)
  — filed as a memory todo for later.

### Tests — new build-time and device-time coverage

Build tests (`tests/ga_tests/run_build_tests.sh`):

- **NB-REG-01..05** — register script + unit + ConditionPathExists guard +
  Restart=on-failure + key file perms (when secret was baked).
- **HA-INIT-01..06** — ga-ha-init script + unit + DNS/watchdog/tz/weather/
  auto-update content checks + marker logic + ordering after supervisor +
  enabled at boot.
- **EMMC-ERASE-01..05** — script + unit + safety-check-present +
  marker-guarded + ordering before supervisor + enabled at boot.

Device tests (new categories under `tests/ga_tests/`):

- **`netbird_reg/test.sh`** (NB-REG-D-01..07) — script present, service
  active, daemon NOT NeedsLogin, NetBird IP assigned, Management plane
  connected.
- **`ha_init/test.sh`** (HA-INIT-D-01..10) — service active, marker written,
  DNS `fallback=false`, Cloudflare servers present, auto-update OFF,
  timezone Europe/Berlin, addon watchdog enabled, idempotent re-run guard.
- **`emmc_erase/test.sh`** (EMMC-ERASE-D-01..07) — service active, marker
  with method= field, /dev/mmcblk0 first 64 KiB is zeros, root still on
  mmcblk2 (SD).

### Provisioner shrinkage

After this commit + the morning SSH bake + tomorrow's planned bakes (50,
61, 65, 70 Tailscale), ga-flasher-py's 43 stages collapse to ~21
irreducible per-device + infrastructure stages. Audit in
`memory/feedback_*` and the V1.2-CLEAN-REBUILD doc.

---

## 16.3.1.2 (V1.2-clean) — in flight, 2026-05-27 update

This release is being iterated on the `ga/v1.2-clean-rebuild` branch and
ships as `bos_ihost-16.3.1.2_prod_<timestamp>.img.xz`. Two earlier
build-iteration tracks (the bake-vibe_addons + ga-bootstrap chain
2026-05-22..26) are documented in their commits — entries here cover the
deltas since the last commit on this branch (`6c7b71c62`, 2026-05-26).

### Added — operator SSH key baked into the image

- **`buildroot-external/rootfs-overlay/usr/share/ga-ssh/authorized_keys`** —
  new file on the rootfs containing the GA operator's SSH pubkey
  (`HomeassistantGreen0.pem`). Source of truth for keys that should reach
  every freshly-flashed device. Multi-line; lines starting with `#` are
  comments, one OpenSSH pubkey per line.
- **`buildroot-external/rootfs-overlay/usr/libexec/hassos-overlay`** —
  extended to seed `/mnt/overlay/root/.ssh/authorized_keys` from the
  baked file on first boot. Guarded by `[ ! -f ]` so operator-added keys
  persist across reboots and slot swaps. Script header was also
  expanded with an architecture comment block explaining the
  rootfs / overlay / bind-mount split — the why-this-script-exists
  background that wasn't documented anywhere else.

**Why:** HAOS dropbear has `ConditionFileNotEmpty=/root/.ssh/authorized_keys`.
`/root/.ssh` is bind-mounted from `/mnt/overlay/root/.ssh` (the overlay
partition, sdc7 on iHost), which is empty on a freshly-flashed device.
Without the seed step, dropbear NEVER starts on first boot and the device
is unreachable except via serial console. Discovered live on KIB-SON-31
2026-05-27 — device looked healthy (`.ga_os = v1.2-clean`, `.ga_converged`
present, supervisor up, addons running) but port 22222 was always refused.

See [[serial-login-v12-clean]] memory for the broader serial-vs-SSH
context this fills.

### Tests — new build-time + device-time coverage

Build tests in [`tests/ga_tests/run_build_tests.sh`](tests/ga_tests/run_build_tests.sh):

- **SSH-01..05** — operator SSH key baked + correctly seeded:
  - SSH-01: `/usr/share/ga-ssh/authorized_keys` baked on rootfs
  - SSH-02: file contains ≥ 1 valid OpenSSH pubkey line
  - SSH-03: file perms are safe (0644 / 0640 / 0600 / 0400)
  - SSH-04: hassos-overlay references both source + destination paths
  - SSH-04b: hassos-overlay seed is guarded with `[ ! -f ]`
  - SSH-05: dropbear unit's `ConditionFileNotEmpty` invariant unchanged
- **BS-RETRY-01..02** — ga-bootstrap exponential-backoff retry for
  `ha store add` (regression guard for commit `9b6c28198`):
  - BS-RETRY-01: exact backoff sequence (`0 10 30 60 120 240`)
  - BS-RETRY-02: `addon_repo_present` verification after `ha store add`
- **BS-JQ-01..02** — ga-bootstrap `addon_installed` checks version VALUE
  not KEY (regression guard for commit `feba8fa12`):
  - BS-JQ-01: jq pattern `.data.version // .version` present
  - BS-JQ-02: broken `grep -q '"version"'` pattern absent
- **NB-INT-01..02** — NetBird binary integrity (regression guard for
  commit `11038a1ef`):
  - NB-INT-01: NetBird rootfs binary embeds expected `NETBIRD_TAG`
  - NB-INT-02: `scripts/ga_build.sh` uses `grep -a` (not the broken
    `strings | grep` pipe that silently misses non-loadable ELF sections)

Device tests in [`tests/ga_tests/ssh_access/test.sh`](tests/ga_tests/ssh_access/test.sh):

- **SSH-D-01..13** — operator SSH actually works on the running device:
  source-of-truth on rootfs, overlay seed presence + perms, content
  match between rootfs and overlay, bind-mount active, dropbear up,
  `ConditionResult` SAT, listener on port 22222, banner exchange.

### Fixed — root-cause of "fresh-flash device unreachable via SSH"

Devices flashed prior to this commit boot fine, converge fine, register
with NetBird, but dropbear never starts → port 22222 closed forever.
**Operator-side mitigation for already-deployed devices**: manually
seed `/mnt/overlay/root/.ssh/authorized_keys` via SD-mux + a `sudo install`
write. From this build forward, no manual seed is needed.

### Changed — NetBird bumped 0.66.2 → 0.71.4

Five minor versions, ~60 days of upstream changes. The only release in
the window with non-empty release notes was **0.68.0**:

- Added **NAT-PMP/UPnP support** (`pull/5202`) — material win for
  residential NAT'd iHost devices; clients can now punch holes
  themselves instead of always going through `relay.netbird.io`.
- `[client] Add TCP DNS support for local listener` — only matters
  if NetBird's local DNS is in use.
- Various daemon stability fixes (SSH server deadlock, network
  collection on down interfaces, etc.) — not directly used by us.

0.69.0, 0.70.0, 0.71.0, 0.71.4 have empty release notes; we're
trusting the version number. Bump motivated specifically by
KIB-SON-31's "NetBird stuck Connecting" failure observed today —
hypothesis is that one of the daemon-stability fixes between 0.66
and 0.71 may improve handshake reliability. Will be re-tested
against KIB-SON-31 on this image's first flash.

Updated in three places, all kept in lock-step by `ga_build.sh`'s
NetBird version-consistency check (which would fail the build if any
of them drift):
- `scripts/ga_build.sh` — `NETBIRD_TAG="${NETBIRD_TAG:-v0.71.4}"`
- `buildroot-external/package/netbird/netbird.mk` — `NETBIRD_VERSION = refs/tags/v0.71.4` + the embedded `-X version.version=0.71.4` ldflag
- `scripts/ga_build.sh` comment block (default-value documentation)

NB-INT-01 (added above) auto-tracks the bump — it sources the
`NETBIRD_TAG` line through bash and `grep -qaF`s the result against
the rootfs binary, so any future bump that fails to update one
of the three places will fail NB-INT-01 too.

### Notes

- The pubkey baked in is the existing `HomeassistantGreen0.pub`. To add
  another operator's key, edit
  `buildroot-external/rootfs-overlay/usr/share/ga-ssh/authorized_keys`
  (one pubkey per line) and rebuild — already-deployed devices keep their
  existing `authorized_keys` (the seed is non-destructive).
- This is a **rootfs-only change** — no Core / Supervisor / addon image
  bumps. RAUC OTA from any V1.2-clean device to this build is in-place
  (NetBird binary swap survives a RAUC slot-flip; daemon restart
  automatic via systemd unit re-enable on first boot of the new slot).
