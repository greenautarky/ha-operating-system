#!/usr/bin/env bash
# =============================================================================
# rauc_e2e.sh — a REAL RAUC runs the LIVE install_spl() (Odoo #1277, ADR-0047)
# =============================================================================
# selftest.sh calls the hook directly. This proves the seam with RAUC itself: the
# bundle's `spl` image has an `install` hook (as in the real manifest template), RAUC
# runs the LIVE patched hook for it with RAUC_SLOT_CLASS=spl and RAUC_IMAGE_NAME,
#   * a differing disk is written and verified, the install succeeds
#   * installing the SAME bundle again writes NOTHING (disk mtime and the hook's own
#     log) and still succeeds
#   * a disk that cannot be written (chattr +i: even root gets EPERM) makes the install
#     FAIL, RAUC reports the hook's reason ("NOT verified ... do NOT reboot"), exit 14
# Sandbox: throwaway CA + signing key, raw slot FILES, bootloader=noop, `rauc service`
# on a private D-Bus session bus, compatible haos-dsgw210 (no vccio5 pin). The disk is a
# file-backed GPT image given to the SERVICE through findfs/lsblk shims in its PATH (the hook has no test overrides).
# Needs root (loop + dm-verity mounts): root or passwordless sudo; RAUC=<path> to override.
# -----------------------------------------------------------------------------
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"
RAUC="${RAUC:-$(command -v rauc || true)}"
fails=0; ran=0
ok()  { ran=$((ran+1)); echo "  ok    $*"; }
bad() { ran=$((ran+1)); fails=$((fails+1)); echo "  FAIL  $*"; }
[[ -n "$RAUC" && -x "$RAUC" ]] || { echo "FATAL: no rauc binary (set RAUC=)"; exit 1; }
SUDO=""; [[ "$(id -u)" == 0 ]] || SUDO="sudo -n"
$SUDO true 2>/dev/null || { echo "FATAL: needs root or passwordless sudo"; exit 1; }
for t in dbus-run-session sfdisk jq python3 chattr; do command -v "$t" >/dev/null || { echo "FATAL: $t missing"; exit 1; }; done
echo "=== install_spl through a real RAUC: $("$RAUC" --version) ==="

W="$(mktemp -d -p "${GA_GATE_TMP:-${TMPDIR:-/tmp}}" rauc-spl-e2e.XXXXXX)"
trap '[ -n "${KEEP:-}" ] && { echo "kept $W"; exit; }; $SUDO chattr -i "$W/disk.img" 2>/dev/null; $SUDO rm -rf "$W"' EXIT
fx() { python3 -I "$HERE/fx.py" "$@"; }
bash "$ROOT/scripts/apply-haos-patches.sh" --cat buildroot-external/ota/rauc-hook > "$W/hook" 2>/dev/null \
  || { echo "FATAL: cannot extract the patched rauc-hook"; exit 1; }
grep -q 'ga_spl_cmp()' "$W/hook" || { echo "FATAL: the patched rauc-hook has no ga_spl_cmp"; exit 1; }
# the production hook has no test seams; the copy that RAUC runs differs in two literals only: the marker
# path (so the sandbox never touches /mnt/data) and the drop_caches write (so it never drops the host's caches)
python3 -I - "$W/hook" "$W/marker" <<'PYX' || { echo "FATAL: a literal is missing in the hook"; exit 1; }
import sys
s = open(sys.argv[1]).read()
m = "/mnt/data/ga-bootloader-unverified"; d = "echo 3 > /proc/sys/vm/drop_caches"
if s.count(m) < 1 or s.count(d) < 1: sys.exit(1)
open(sys.argv[1], "w").write(s.replace(m, sys.argv[2]).replace(d, "true"))
PYX
chmod +x "$W/hook"
cd "$W" || exit 1
openssl req -x509 -newkey rsa:2048 -nodes -keyout ca.key -out ca.pem -days 2 -subj "/CN=spl-e2e-ca" -addext basicConstraints=critical,CA:TRUE >/dev/null 2>&1
openssl req -newkey rsa:2048 -nodes -keyout sign.key -out sign.csr -subj "/CN=spl-e2e-sign" >/dev/null 2>&1
openssl x509 -req -in sign.csr -CA ca.pem -CAkey ca.key -CAcreateserial -out sign.pem -days 2 >/dev/null 2>&1
[[ -s sign.pem ]] || { echo "FATAL: could not mint throwaway certificates"; exit 1; }

SZ=2097152
mkdir -p c
printf '[update]\ncompatible=haos-dsgw210\nversion=18.4.1.99\n\n[bundle]\nformat=verity\n\n[hooks]\nfilename=hook\n\n[image.rootfs]\nfilename=rootfs.img\n\n[image.spl]\nfilename=spl.img\nhooks=install;\n' > c/manifest.raucm
cp hook c/hook
{ printf 'PAYLOAD-SPL\n'; head -c 65536 /dev/urandom; } > c/rootfs.img
fx mkimg c/spl.img $SZ 31
"$RAUC" bundle --cert=sign.pem --key=sign.key --keyring=ca.pem c "$W/b.raucb" >/dev/null 2>&1 || { echo "FATAL: rauc bundle failed"; exit 1; }

mkdir -p mnt
cat > system.conf <<EOS
[system]
compatible=haos-dsgw210
bootloader=noop
mountprefix=$W/mnt
statusfile=$W/rauc.db

[keyring]
path=$W/ca.pem

[slot.spl.0]
device=$W/splslot.img
type=raw

[slot.rootfs.0]
device=$W/slotA.img
type=raw
bootname=A

[slot.rootfs.1]
device=$W/slotB.img
type=raw
bootname=B
EOS
truncate -s 128K splslot.img slotA.img slotB.img

# findfs / lsblk as a device has them: the hook builds /dev/<lsblk output>, and /dev/../abs/path is the file
mkdir -p shimbin
printf '#!/bin/sh\necho /dev/null\n' > shimbin/findfs
printf '#!/bin/sh\necho "..%s/disk.img"\n' "$W" > shimbin/lsblk
chmod +x shimbin/findfs shimbin/lsblk
cat > run-install.sh <<'EOS'
#!/bin/sh
# $1 rauc  $2 workdir — the service gets the disk and the fakes; the client nothing
export DBUS_STARTER_BUS_TYPE=session
env PATH="$2/shimbin:$PATH" "$1" service --conf="$2/system.conf" --override-boot-slot=A >"$2/service.log" 2>&1 &
svc=$!
i=0; until "$1" status >/dev/null 2>&1 || [ $i -ge 20 ]; do i=$((i+1)); sleep 0.5; done
"$1" install "$2/b.raucb"; rc=$?
kill $svc 2>/dev/null; wait $svc 2>/dev/null
exit $rc
EOS
mkdisk() {
  rm -f disk.img; truncate -s 64M disk.img
  dd if=/dev/urandom of=disk.img bs=1M seek=16 count=47 conv=notrunc 2>/dev/null
  printf 'label: gpt\nfirst-lba: 34\nstart=32768, size=65536, type=EBD0A0A2-B9E5-4433-87C0-68B6B72699C7, name=hassos-boot\n' | sfdisk -q disk.img >/dev/null 2>&1
}
install() { $SUDO dbus-run-session -- sh "$W/run-install.sh" "$RAUC" "$W" > "$W/install.out" 2>&1; RC=$?; LOG="$(cat "$W/install.out" "$W/service.log" 2>/dev/null)"; }
iso() { $SUDO chown "$(id -u)" disk.img 2>/dev/null; }

mkdisk
install; iso
[[ $RC == 0 && "$(fx region disk.img gpt c/spl.img)" == equal && "$LOG" == *"differs from spl.img - writing it"* && "$LOG" == *"verified (attempt 1)"* && ! -e marker ]] \
  && ok "differing disk: RAUC installs, the hook writes and verifies, the region equals spl.img" \
  || bad "differing disk: rc=$RC region=$(fx region disk.img gpt c/spl.img) :: $(grep -E 'GA SPL|rror' <<<"$LOG" | tail -3 | tr '\n' ' ')"

M0="$(fx mtime disk.img)"
install; iso
[[ $RC == 0 && "$(fx mtime disk.img)" == "$M0" && "$LOG" == *"identical to spl.img"*"not written"* && "$LOG" != *"writing it"* ]] \
  && ok "the same bundle again: RAUC installs, the disk was not written (mtime unchanged, hook logged it)" \
  || bad "same bundle again: rc=$RC mtime-moved=$([[ "$(fx mtime disk.img)" == "$M0" ]] && echo no || echo YES) :: $(grep -E 'GA SPL|rror' <<<"$LOG" | tail -3 | tr '\n' ' ')"

mkdisk; $SUDO chattr +i disk.img 2>/dev/null || { echo "FATAL: chattr +i not supported here (use a ext4 GA_GATE_TMP)"; exit 1; }
install; $SUDO chattr -i disk.img
[[ $RC != 0 && "$LOG" == *"NOT verified"*"do NOT reboot"* && "$LOG" == *"3 write attempts"* && "$LOG" == *"exited with code 14"* && -f marker ]] \
  && ok "unwritable disk: RAUC's install FAILS (rc=$RC), reports the hook's reason, and the unverified marker is kept" \
  || bad "unwritable disk: rc=$RC :: $(grep -E 'GA SPL|rror|Hook' <<<"$LOG" | tail -4 | tr '\n' ' ')"
[[ "$LOG" == *"returned"* || "$LOG" == *"Hook"* || "$LOG" == *"hook"* ]] && ok "RAUC names the failing hook in its error" || bad "RAUC's error does not name the hook: $(tail -3 <<<"$LOG" | tr '\n' ' ')"

echo "spl rauc e2e: $((ran - fails))/$ran ok"
[[ $fails -eq 0 && $ran -eq 4 ]]
