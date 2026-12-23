#!/usr/bin/env bash
# selftest.sh - the DSGW-210 radio names (/dev/zigbee, /dev/bluetooth) never depend on the USB
# bus number. The internal hub enumerates as 3-1 on one boot and 4-1 on the next (Odoo #2189);
# KERNELS=="4-1.3" left a bus-3 boot without /dev/zigbee and /dev/bluetooth
# (DUT2, 2026-12-15). Reads the LIVE rules file; ports and controller are pinned here
# (measured: udevadm info on DUT2, ID_PATH=platform-ff5c0000.usb-usb-0:1.3:1.0 for Zigbee).
#   RU-01  exactly one rule per name, and it matches the pinned ID_PATH
#   RU-02  no radio rule keys on KERNELS / DEVPATH with a bus number
# A file without the rules FAILS, it is never skipped.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
RULES="${RULES:-$ROOT/buildroot-dsgw210/board/dusun/dsgw210/rootfs-overlay/usr/lib/udev/rules.d/99-dsgw210.rules}"
[[ -s "$RULES" ]] || { echo "FATAL: $RULES missing"; exit 1; }
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
fails=0; n=0
check() { # check <rules> -> first violated rule, or OK
  python3 -I - "$1" <<'PY'
import re, sys
want = {"zigbee": "platform-ff5c0000.usb-usb-0:1.3:1.0", "bluetooth": "platform-ff5c0000.usb-usb-0:1.2:1.0"}
rules = [l.strip() for l in open(sys.argv[1]) if l.strip() and not l.lstrip().startswith("#")]
for name, path in want.items():
    rs = [r for r in rules if re.search(r'SYMLINK\+?="%s"' % name, r)]
    if len(rs) != 1: print("RU-01 %d rules for %s" % (len(rs), name)); sys.exit()
    r = rs[0]
    if re.search(r'\b(KERNELS|KERNEL|DEVPATH)=="[^"]*\b\d+-\d', r): print("RU-02 %s keys on a bus number" % name); sys.exit()
    if 'ENV{ID_PATH}=="%s"' % path not in r: print("RU-01 %s not on %s" % (name, path)); sys.exit()
print("OK")
PY
}
expect() { n=$((n+1)); local got; got="$(check "$2")"
  if [[ "$got" == "$1"* ]]; then echo "  ok    $3 ($got)"; else echo "  FAIL  $3: want $1, got '$got'"; fails=$((fails+1)); fi; }
mut() { sed -E "$1" "$RULES" > "$2"; cmp -s "$RULES" "$2" && { echo "  FAIL  mutation had no effect: $1"; fails=$((fails+1)); }; return 0; }
expect OK "$RULES" "must-pass: the live rules"
mut 's/ENV\{ID_PATH\}=="platform-ff5c0000.usb-usb-0:1.3:1.0"/KERNELS=="4-1.3"/' "$W/a"; expect RU-02 "$W/a" "must-flag: zigbee back on KERNELS 4-1.3"
mut 's/0:1\.3:1\.0", SYMLINK\+="zigbee"/0:1.2:1.0", SYMLINK+="zigbee"/' "$W/b"; expect RU-01 "$W/b" "must-flag: zigbee on the bluetooth port"
mut '/SYMLINK\+="bluetooth"/d' "$W/c"; expect RU-01 "$W/c" "must-flag: bluetooth rule missing"
mut 's/(ENV\{ID_PATH\}=="platform-ff5c0000.usb-usb-0:1.2:1.0")/KERNELS=="3-1.2", \1/' "$W/d"; expect RU-02 "$W/d" "must-flag: a bus number next to ID_PATH"
: > "$W/e"; expect RU-01 "$W/e" "must-flag: empty file"
echo "dsgw_radio_udev: $n checks, $fails failed"
[[ "$fails" == 0 ]]
