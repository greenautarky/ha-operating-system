#!/usr/bin/env bash
# selftest.sh - the DSGW-210 power button is readable and never switches the device off (Odoo #1138).
# Reads the LIVE device tree source. Pinned facts (measured on DUT2, 2026-12-10):
#   PB-01  a gpio-keys child listens on GPIO1_C7, active low
#   PB-02  its key code is not one systemd-logind acts on (power, sleep, suspend, hibernate, reboot)
#   PB-03  exactly one node uses that pin
# Must-flag cases are mutations of the live file; a file without the node FAILS, it is never skipped.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
DTS="${DTS:-$ROOT/buildroot-dsgw210/board/dusun/dsgw210/dts/rockchip/rk3328-dsgw210.dts}"
[[ -s "$DTS" ]] || { echo "FATAL: $DTS missing"; exit 1; }
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
fails=0; n=0
check() { # check <dts> -> prints the first violated rule, or OK
  python3 - "$1" <<'PY'
import re, sys
s = re.sub(r'/\*.*?\*/', '', open(sys.argv[1]).read(), flags=re.S)
s = re.sub(r'//[^\n]*', '', s)
m = re.search(r'\bgpio-keys\s*\{(.*?)\n\t\};', s, re.S)
if not m: print("PB-01 no gpio-keys node"); sys.exit()
kids = [b for b in re.findall(r'[\w-]+\s*\{(.*?)\}', m.group(1), re.S) if 'RK_PC7' in b]
if not kids or not re.search(r'gpios\s*=\s*<&gpio1\s+RK_PC7\s+GPIO_ACTIVE_LOW>', kids[0]):
    print("PB-01 no active-low key on gpio1 RK_PC7"); sys.exit()
code = re.search(r'linux,code\s*=\s*<(\w+)>', kids[0])
# an allowlist: a new code has to be looked at, numbers included
if not code or code.group(1) not in ("KEY_PROG1",):
    print("PB-02 key code %s is not the reviewed neutral one" % (code.group(1) if code else "missing")); sys.exit()
# GPIO1_C7 is also pin 55 = <1 RK_PC7 ...> in a pinctrl group
if len(re.findall(r'&gpio1\s+(?:RK_PC7|23)\b|<\s*1\s+RK_PC7\b', s)) != 1:
    print("PB-03 gpio1 RK_PC7 is used more than once"); sys.exit()
print("OK")
PY
}
expect() { n=$((n+1)); local got; got="$(check "$2")"
  if [[ "$got" == "$1"* ]]; then echo "  ok    $3 ($got)"; else echo "  FAIL  $3: want $1, got '$got'"; fails=$((fails+1)); fi; }
mut() { # mut <sed-expr> <out> : the mutation must change the file
  sed -E "$1" "$DTS" > "$2"; cmp -s "$DTS" "$2" && { echo "  FAIL  mutation had no effect: $1"; fails=$((fails+1)); }; return 0; }
expect OK "$DTS" "must-pass: the live device tree"
mut 's/<KEY_PROG1>/<KEY_POWER>/' "$W/a"; expect PB-02 "$W/a" "must-flag: KEY_POWER (a long press would power off)"
mut 's/<KEY_PROG1>/<116>/' "$W/b"; expect PB-02 "$W/b" "must-flag: KEY_POWER as a number"
mut 's/&gpio1 RK_PC7 GPIO_ACTIVE_LOW/\&gpio1 RK_PC7 GPIO_ACTIVE_HIGH/' "$W/c"; expect PB-01 "$W/c" "must-flag: wrong polarity"
mut 's/&gpio1 RK_PC7/\&gpio1 RK_PB7/' "$W/d"; expect PB-01 "$W/d" "must-flag: wrong pin"
{ cat "$DTS"; printf '\n&pinctrl { x { y { rockchip,pins = <1 RK_PC7 RK_FUNC_GPIO &pcfg_pull_none>; }; }; };\n'; } > "$W/e"
expect PB-03 "$W/e" "must-flag: a second user of the pin"
: > "$W/f"; expect PB-01 "$W/f" "must-flag: node not found"
echo "dsgw_power_button: $n cases, $fails failed"
[[ $fails -eq 0 && $n -eq 7 ]]
