#!/bin/bash
# nm_dispatcher/selftest.sh - scripts/check-nm-dispatcher.sh (the LIVE script) on small synthetic target trees, and the LIVE 11e
# block of scripts/ga_build.sh:
#   must-pass : a tree with the whole chain and the REAL overlay script
#   must-flag : each link removed or broken on its own (binary, D-Bus file, D-Bus policy, unit, alias, wrong alias target,
#               dispatcher.d writable by others, script missing / not executable / group-writable / a symlink)
#   the build step: 11e stops the build (exit 1) on a tree without the script and lets a good tree through
# A check that finds fewer than the pinned number of verdict lines FAILS (fail closed).
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"; ROOT="$(cd "$HERE/../../.." && pwd)"
CHK="$ROOT/scripts/check-nm-dispatcher.sh"
OVL="$ROOT/buildroot-external/rootfs-overlay/etc/NetworkManager/dispatcher.d/50-ga-uplink-ladder"
W="$(mktemp -d "${TMPDIR:-/tmp}/nmd-XXXXXX")"; trap 'rm -rf "$W"' EXIT
ran=0; bad=0
okk() { ran=$((ran+1)); echo "  ok    $1"; }
no()  { ran=$((ran+1)); bad=$((bad+1)); echo "  FAIL  $1"; }
for f in "$CHK" "$OVL"; do [ -f "$f" ] || { echo "FAIL: $f missing"; exit 1; }; done
[ -x "$OVL" ] || { echo "FAIL: the overlay script is not executable in the repo"; exit 1; }
mk() {   # a complete target
  rm -rf "$W/t"; T="$W/t"
  mkdir -p "$T/usr/libexec" "$T/usr/share/dbus-1/system-services" "$T/usr/share/dbus-1/system.d" "$T/usr/lib/systemd/system" "$T/etc/systemd/system" "$T/etc/NetworkManager/dispatcher.d"
  printf '#!/bin/sh\n' > "$T/usr/libexec/nm-dispatcher"; chmod 755 "$T/usr/libexec/nm-dispatcher"
  printf '[D-BUS Service]\nName=org.freedesktop.nm_dispatcher\nExec=/usr/libexec/nm-dispatcher\nUser=root\nSystemdService=dbus-org.freedesktop.nm-dispatcher.service\n' > "$T/usr/share/dbus-1/system-services/org.freedesktop.nm_dispatcher.service"
  : > "$T/usr/share/dbus-1/system.d/nm-dispatcher.conf"; : > "$T/usr/lib/systemd/system/NetworkManager-dispatcher.service"
  ln -s /usr/lib/systemd/system/NetworkManager-dispatcher.service "$T/etc/systemd/system/dbus-org.freedesktop.nm-dispatcher.service"
  chmod 755 "$T/etc/NetworkManager/dispatcher.d"
  cp "$OVL" "$T/etc/NetworkManager/dispatcher.d/50-ga-uplink-ladder"; chmod 755 "$T/etc/NetworkManager/dispatcher.d/50-ga-uplink-ladder"
}
verdict() { out="$(bash "$CHK" "$W/t" 2>&1)"; rc=$?; }
must_pass() { mk; verdict; if [ "$rc" = 0 ] && [ "$(grep -c '^PASS' <<<"$out")" -ge 8 ]; then okk "MUST-PASS $1"; else no "MUST-PASS $1 (rc=$rc) $(grep '^FAIL' <<<"$out" | head -3)"; fi; }
must_flag() { mk; eval "$2"; verdict; if [ "$rc" = 1 ] && grep -q '^FAIL' <<<"$out"; then okk "MUST-FLAG $1"; else no "MUST-FLAG $1 (rc=$rc, not flagged)"; fi; }
must_pass "the whole chain with the real overlay script"
T="$W/t"
must_flag "no nm-dispatcher binary"            'rm -f "$T/usr/libexec/nm-dispatcher"'
must_flag "nm-dispatcher not executable"       'chmod 644 "$T/usr/libexec/nm-dispatcher"'
must_flag "no D-Bus activation file"           'rm -f "$T/usr/share/dbus-1/system-services/org.freedesktop.nm_dispatcher.service"'
must_flag "D-Bus file without SystemdService"  'sed -i "/SystemdService/d" "$T/usr/share/dbus-1/system-services/org.freedesktop.nm_dispatcher.service"'
must_flag "no D-Bus bus policy"                'rm -f "$T/usr/share/dbus-1/system.d/nm-dispatcher.conf"'
must_flag "no systemd unit"                    'rm -f "$T/usr/lib/systemd/system/NetworkManager-dispatcher.service"'
must_flag "no dbus-org alias link"             'rm -f "$T/etc/systemd/system/dbus-org.freedesktop.nm-dispatcher.service"'
must_flag "alias link to the wrong unit"       'ln -sf /dev/null "$T/etc/systemd/system/dbus-org.freedesktop.nm-dispatcher.service"'
must_flag "dispatcher.d writable by others"    'chmod 777 "$T/etc/NetworkManager/dispatcher.d"'
must_flag "dispatcher script missing"          'rm -f "$T/etc/NetworkManager/dispatcher.d/50-ga-uplink-ladder"'
must_flag "dispatcher script not executable"   'chmod 644 "$T/etc/NetworkManager/dispatcher.d/50-ga-uplink-ladder"'
must_flag "dispatcher script group-writable"   'chmod 775 "$T/etc/NetworkManager/dispatcher.d/50-ga-uplink-ladder"'
must_flag "dispatcher script is a symlink"     'mv "$T/etc/NetworkManager/dispatcher.d/50-ga-uplink-ladder" "$W/elsewhere"; ln -s "$W/elsewhere" "$T/etc/NetworkManager/dispatcher.d/50-ga-uplink-ladder"'
out="$(bash "$CHK" "$W/does-not-exist" 2>&1)"; rc=$?; [ "$rc" = 2 ] && okk "MUST-FLAG no target tree: exit 2 (could not judge)" || no "no target tree gave rc=$rc"
echo "== the LIVE 11e block of ga_build.sh"
sed -n '/^# 11e) /,/^# RAUC keyring audit/p' "$ROOT/scripts/ga_build.sh" > "$W/11e.sh"
[ "$(grep -c check-nm-dispatcher.sh "$W/11e.sh")" -ge 1 ] && okk "the block is there and calls the check" || no "ga_build.sh has no 11e block calling check-nm-dispatcher.sh"
run11e() { rm -rf "$W/o"; mkdir -p "$W/o/images/reports"; cp -a "$W/t" "$W/o/target"; ( set -euo pipefail; SCRIPT_DIR="$ROOT/scripts" OUT="$W/o"; . "$W/11e.sh" ) >/dev/null 2>&1; }
mk; run11e; [ $? = 0 ] && okk "11e lets a complete tree through" || no "11e stopped a complete tree"
mk; rm -f "$W/t/etc/NetworkManager/dispatcher.d/50-ga-uplink-ladder"; run11e; [ $? = 1 ] && okk "11e STOPS the build (exit 1) when the dispatcher script is not in the image" || no "11e did not stop a tree without the script"
echo "$ran checks, $bad failed"
[ "$ran" -ge 18 ] && [ "$bad" = 0 ]
