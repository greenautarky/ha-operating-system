#!/bin/bash
# check-nm-dispatcher.sh <target> - the NetworkManager dispatcher path that starts the uplink ladder on a pulled cable
# (Odoo #2373, buildroot-external/rootfs-overlay/etc/NetworkManager/dispatcher.d/50-ga-uplink-ladder) can only work when the
# image carries every link of the chain. Each missing link means the trigger silently never fires, so each is a red here:
#   nm-dispatcher binary, its D-Bus activation (service file naming the systemd unit, bus policy), the systemd unit and the
#   dbus-org alias link, a dispatcher.d only root can write, and our script: a regular file, executable, not group/other-writable,
#   owned by root (judged only when this runs as root: a CI fixture is extracted by a normal user).
# Exit 0 = every piece present, 1 = something missing (listed), 2 = no target tree to judge.
# Run by scripts/ga_build.sh (11e) on the real target of every bake; self-test: tests/gates/nm_dispatcher/selftest.sh.
set -u
T="${1:-}"
[ -n "$T" ] && [ -d "$T/usr" ] || { echo "FAIL: no target tree to judge: '${T}'"; exit 2; }
bad=0
ok()  { echo "PASS  $1"; }
no()  { echo "FAIL  $1"; bad=$((bad+1)); }
# shellcheck disable=SC2016
chk() { if eval "$2"; then ok "$1"; else no "$1"; fi; }
writable_by_others() { case "$(stat -c %a "$1" 2>/dev/null || echo 777)" in *[2367][0-7]|*[0-7][2367]) return 0 ;; *) return 1 ;; esac; }
# shellcheck disable=SC2034  # D and S are used inside the eval-ed check strings
D="$T/etc/NetworkManager/dispatcher.d"; S="$D/50-ga-uplink-ladder"
chk "nm-dispatcher binary (usr/libexec/nm-dispatcher) is executable" '[ -x "$T/usr/libexec/nm-dispatcher" ]'
chk "D-Bus activation file names the systemd unit" 'grep -qx "SystemdService=dbus-org.freedesktop.nm-dispatcher.service" "$T/usr/share/dbus-1/system-services/org.freedesktop.nm_dispatcher.service" 2>/dev/null'
chk "D-Bus bus policy nm-dispatcher.conf is present" '[ -f "$T/usr/share/dbus-1/system.d/nm-dispatcher.conf" ]'
chk "systemd unit NetworkManager-dispatcher.service is present" '[ -f "$T/usr/lib/systemd/system/NetworkManager-dispatcher.service" ]'
chk "alias dbus-org.freedesktop.nm-dispatcher.service links to that unit" '[ "$(readlink "$T/etc/systemd/system/dbus-org.freedesktop.nm-dispatcher.service" 2>/dev/null)" = /usr/lib/systemd/system/NetworkManager-dispatcher.service ]'
chk "dispatcher.d exists and is not group/other-writable" '[ -d "$D" ] && ! writable_by_others "$D"'
chk "50-ga-uplink-ladder is a regular, executable file" '[ -f "$S" ] && [ ! -L "$S" ] && [ -x "$S" ]'
chk "50-ga-uplink-ladder is not group/other-writable" '[ -f "$S" ] && ! writable_by_others "$S"'
if [ "$(id -u)" = 0 ]; then
  chk "50-ga-uplink-ladder and dispatcher.d are owned by root (NM refuses other owners)" '[ "$(stat -c %u "$S" 2>/dev/null)" = 0 ] && [ "$(stat -c %u "$D" 2>/dev/null)" = 0 ]'
else
  echo "NOTE  not root: the owner of the script is not judged here"
fi
echo "nm-dispatcher check: ${bad} problem(s)"
[ "$bad" = 0 ]
