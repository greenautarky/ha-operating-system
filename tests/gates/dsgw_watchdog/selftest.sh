#!/usr/bin/env bash
# selftest.sh - the DSGW-210 runtime watchdog is 30 s like the iHost, with a valid pre-timeout.
# Until 2026-12-15 the DSGW ran the common HAOS 300 s while a comment called that "the same as
# on the iHost" (30 s). Reads the LIVE DSGW drop-ins and merges them the way systemd does
# (all system.conf.d directories, ordered by file name, later wins per key; a file in /etc
# hides a same-named one in /usr/lib). The common HAOS drop-in lives in the haos submodule;
# its value is pinned here as a fact of HAOS 18.4 (usr/lib/systemd/system.conf.d/watchdog.conf:
# RuntimeWatchdogSec=300), so a DSGW file that loses the sort against it is caught.
#   WD-01  effective RuntimeWatchdogSec = 30 s
#   WD-02  effective RuntimeWatchdogPreSec > 0 and < RuntimeWatchdogSec (dw_wdt needs a
#          non-zero value for the panic + ramoops record; systemd refuses pre >= timeout)
#   WD-03  WatchdogDevice = /dev/watchdog0
# No DSGW drop-in found FAILS. Must-flag cases are mutations of the live files.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
OVL="${OVL:-$ROOT/buildroot-dsgw210/board/dusun/dsgw210/rootfs-overlay}"
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
fails=0; n=0
check() { # check <overlay dir> -> first violated rule, or OK
  python3 -I - "$1" <<'PY'
import os, re, sys
ovl = sys.argv[1]
files = {"watchdog.conf": ("usr/lib", "[Manager]\nRuntimeWatchdogSec=300\n")}   # common HAOS 18.4 (pinned)
found = 0
for d in ("usr/lib", "etc"):                      # /etc hides a same-named /usr/lib file
    p = os.path.join(ovl, d, "systemd/system.conf.d")
    if os.path.isdir(p):
        for f in os.listdir(p):
            if f.endswith(".conf"):
                files[f] = (d, open(os.path.join(p, f)).read()); found += 1
if not found: print("WD-00 no DSGW system.conf.d drop-in"); sys.exit()
eff = {}
for name in sorted(files):
    sect = None
    for line in files[name][1].splitlines():
        line = line.strip()
        if not line or line[0] in "#;": continue
        if line.startswith("["): sect = line; continue
        if sect == "[Manager]" and "=" in line:
            k, v = line.split("=", 1); eff[k.strip()] = v.strip()
def sec(v):
    m = re.fullmatch(r"(\d+)\s*(s|sec|min|m)?", v or "")
    if not m: return None
    return int(m.group(1)) * (60 if m.group(2) in ("min", "m") else 1)
t, pre = sec(eff.get("RuntimeWatchdogSec")), sec(eff.get("RuntimeWatchdogPreSec", "0"))
if t != 30: print("WD-01 RuntimeWatchdogSec %r" % eff.get("RuntimeWatchdogSec")); sys.exit()
if not pre or pre >= t: print("WD-02 RuntimeWatchdogPreSec %r" % eff.get("RuntimeWatchdogPreSec")); sys.exit()
if eff.get("WatchdogDevice") != "/dev/watchdog0": print("WD-03 WatchdogDevice %r" % eff.get("WatchdogDevice")); sys.exit()
print("OK")
PY
}
expect() { n=$((n+1)); local got; got="$(check "$2")"
  if [[ "$got" == "$1"* ]]; then echo "  ok    $3 ($got)"; else echo "  FAIL  $3: want $1, got '$got'"; fails=$((fails+1)); fi; }
mutant() { rm -rf "$W/m"; cp -a "$OVL" "$W/m"; }    # a fresh copy of the live overlay
Z="usr/lib/systemd/system.conf.d/zz-dsgw210-runtime-watchdog.conf"; T="etc/systemd/system.conf.d/10-dsgw210-watchdog.conf"
expect OK "$OVL" "must-pass: the live DSGW overlay"
mutant; rm "$W/m/$Z"; expect WD-01 "$W/m" "must-flag: no DSGW timeout drop-in (common 300 s wins)"
mutant; mv "$W/m/$Z" "$W/m/usr/lib/systemd/system.conf.d/05-dsgw210-runtime-watchdog.conf"; expect WD-01 "$W/m" "must-flag: sorts before watchdog.conf"
mutant; sed -i 's/^RuntimeWatchdogSec=.*/RuntimeWatchdogSec=5min/' "$W/m/$Z"; expect WD-01 "$W/m" "must-flag: 5min"
mutant; sed -i 's/^RuntimeWatchdogPreSec=.*/RuntimeWatchdogPreSec=60/' "$W/m/$T"; expect WD-02 "$W/m" "must-flag: pre-timeout 60 >= 30"
mutant; sed -i '/^RuntimeWatchdogPreSec=/d' "$W/m/$T"; expect WD-02 "$W/m" "must-flag: no pre-timeout (no ramoops record)"
mutant; rm -rf "$W/m/usr/lib/systemd/system.conf.d" "$W/m/etc/systemd/system.conf.d"; expect WD-00 "$W/m" "must-flag: no drop-in at all"
echo "dsgw_watchdog: $n checks, $fails failed"
[[ "$fails" == 0 ]]
