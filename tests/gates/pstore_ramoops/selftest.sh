#!/usr/bin/env bash
# pstore_ramoops/selftest.sh - kernel crash and hang evidence survives a reboot (Odoo #2101),
# on BOTH boards, and the collector that keeps it works and fails LOUDLY.
#
# WHY
#   A panic or a hang that leaves nothing behind cannot be diagnosed (#2098, #2230,
#   #2141). Four halves must hold together and each rots on its own: the DRAM region
#   (device tree), the driver being built in (kernel config), the kernel actually
#   panicking on a hang (kernel config), and something that moves the record to the
#   data partition and empties pstore for the next crash (ga-pstore-collect).
#
# WHAT IT CHECKS - check_dt, check_kcfg, check_overlay run over fixtures AND the live tree
#   DT_COMPAT   the node is compatible "ramoops"
#   DT_SIZE     region size is exactly the pinned 1 MiB
#   DT_RANGE    region lies in [0x10000000, 0x38000000): above everything SPL/U-Boot
#               use before the kernel (all below 0x0a400000, OP-TEE hole included), above
#               bootm's 256 MiB relocation window, in low memory, below U-Boot's relocation
#               at the top of a 1 GiB board
#   DT_ALIGN    base aligned to 64 KiB
#   DT_ZONES    console, record, pmsg are powers of two (pmsg/ftrace may be 0), console > 0,
#               record > 0, and at least 2 dmesg records fit
#   DT_PMSG     (iHost) pmsg-size > 0: ga-storage-watchdog writes its reason to /dev/pmsg0
#   KC_RAM      effective PSTORE_RAM=y (built in, not =m: registered before user space)
#   KC_CONSOLE  effective PSTORE_CONSOLE=y
#   KC_PMSG     (iHost) effective PSTORE_PMSG=y
#   KC_HUNG     DETECT_HUNG_TASK=y and BOOTPARAM_HUNG_TASK_PANIC=y
#   KC_HUNGT    DEFAULT_HUNG_TASK_TIMEOUT in 120..600 s (lower = false reboots on a slow card)
#   KC_SOFT     SOFTLOCKUP_DETECTOR=y and BOOTPARAM_SOFTLOCKUP_PANIC=y
#   KC_PANICT   PANIC_TIMEOUT in 1..30 s (a panic must reboot by itself)
#   KC_NOOOPS   PANIC_ON_OOPS stays OFF (decision: an oops in one driver thread must not
#               reboot a heating controller; the oops is recorded anyway)
#   KC_ORDER    the board's GA kernel.config is the LAST fragment in the defconfig
#   OV_SCRIPT   usr/libexec/ga-pstore-collect is executable
#   OV_UNIT     the unit runs it After= the data mount AND ga-boot-check, is linked in
#               sysinit.target.wants, and does not use ConditionDirectoryNotEmpty
#   OV_SYSTEMD  usr/lib/systemd/pstore.conf.d sets Storage=none and Unlink=no (last wins),
#               otherwise systemd-pstore deletes the records before the data partition
#               is mounted
#
# BEHAVIOUR (live script, stub pstore and data dirs)
#   B1 panic record -> archived, pstore emptied, <4> line names the panic message,
#      status JSON "archived", verdict published
#   B2 clean boot, console record only -> drained silently: nothing archived, no <4>
#   B3 unclean boot, no panic record -> console + pmsg archived, <4> line
#   B4 empty pstore -> no warning; B5 no pstore at all -> exit 0
#   B6 copy fails -> the record STAYS in pstore, <3> line
#   B7 copy truncates -> the record STAYS (the size check, not the exit code, decides)
#   B8 data partition full -> the record STAYS, <3> line
#   B9 retention -> exactly KEEP (10) newest archives
#   M1..M4 RED: mutants of the live script (size check removed / drain-always /
#      warning demoted / retention removed) must each be caught by their own case
#
# Fixtures: must-fail/<name>/ breaks exactly one check and is flagged with exactly the
# tags in EXPECT; must-pass/<name>/ must be clean. A fixture holds optionally kernel.config
# (the effective chain, one file), ramoops.dts (the node), overlay/ (a tree), plus a
# PARAMS file ("cells=1 pmsg=1 kc=1 dt=1 ov=1" - which checks apply).
#
# Exit 0 = green, 1 = a verdict failed, 2 = could not check (never green).
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
HERE="$ROOT/tests/gates/pstore_ramoops"
die2() { echo "ERROR (could not check): $*" >&2; exit 2; }
pass=0 fail=0
ok()  { pass=$((pass + 1)); echo "  ok    $1"; }
bad() { fail=$((fail + 1)); echo "  FAIL  $1"; }
command -v dtc >/dev/null && command -v fdtget >/dev/null || die2 "dtc/fdtget (device-tree-compiler) not installed"

W="$(mktemp -d "${TMPDIR:-/tmp}/pstore-gate.XXXXXX")"
trap 'rm -rf "$W"' EXIT

# ---- helpers ---------------------------------------------------------------------
# kc_eff <SYM> <files...> -> effective value: last assignment wins; "n" for "is not set"
kc_eff() {
  local s="$1"; shift
  awk -v s="CONFIG_$s" '
    $0 ~ "^"s"=" { v=substr($0, length(s)+2) }
    $0 == "# "s" is not set" { v="n" }
    END { print v }' "$@" 2>/dev/null
}
hex() { printf '%d' "$1" 2>/dev/null; }
is_pow2() { [ "$1" -gt 0 ] && [ $(( $1 & ($1 - 1) )) -eq 0 ]; }

# dt_wrap <cells> <nodefile> -> compilable dts on stdout
dt_wrap() {
  printf '/dts-v1/;\n/ {\n #address-cells = <%s>;\n #size-cells = <%s>;\n reserved-memory {\n  #address-cells = <%s>;\n  #size-cells = <%s>;\n  ranges;\n' "$1" "$1" "$1" "$1"
  cat "$2"
  printf ' };\n};\n'
}
# dt_node <file> -> the ramoops node (from "ramoops@" to its closing "};"), a leading "+" stripped
dt_node() {
  sed 's/^+//' "$1" | awk '/ramoops@/ {on=1} on {print} on && /^[[:space:]]*};[[:space:]]*$/ {exit}'
}

# check_dt <cells> <pmsg 0|1> <nodefile> -> one TAG per failed check
check_dt() {
  local cells="$1" needpmsg="$2" node="$3" dts dtb n base size con rec pmsg ftr
  [ -s "$node" ] || { echo DT_COMPAT; return; }
  dts="$W/dt.$$.dts"; dtb="$W/dt.$$.dtb"
  dt_wrap "$cells" "$node" > "$dts"
  dtc -I dts -O dtb -o "$dtb" "$dts" >/dev/null 2>&1 || { echo DT_COMPAT; return; }
  n="/reserved-memory/$(fdtget -l "$dtb" /reserved-memory 2>/dev/null | head -1)"
  [ "$(fdtget "$dtb" "$n" compatible 2>/dev/null)" = ramoops ] || echo DT_COMPAT
  if [ "$cells" = 2 ]; then
    read -r bh bl sh sl <<<"$(fdtget -t x "$dtb" "$n" reg 2>/dev/null)"
    base=$(( (0x${bh:-0} << 32) | 0x${bl:-0} )); size=$(( (0x${sh:-0} << 32) | 0x${sl:-0} ))
  else
    read -r b s <<<"$(fdtget -t x "$dtb" "$n" reg 2>/dev/null)"
    base=$(( 0x${b:-0} )); size=$(( 0x${s:-0} ))
  fi
  [ "$size" -eq 1048576 ] || echo DT_SIZE
  { [ "$base" -ge $((0x10000000)) ] && [ $((base + size)) -le $((0x38000000)) ]; } || echo DT_RANGE
  [ $(( base % 65536 )) -eq 0 ] || echo DT_ALIGN
  con="$(fdtget -t x "$dtb" "$n" console-size 2>/dev/null)"; rec="$(fdtget -t x "$dtb" "$n" record-size 2>/dev/null)"
  pmsg="$(fdtget -t x "$dtb" "$n" pmsg-size 2>/dev/null)"; ftr="$(fdtget -t x "$dtb" "$n" ftrace-size 2>/dev/null)"
  con=$(( 0x${con:-0} )); rec=$(( 0x${rec:-0} )); pmsg=$(( 0x${pmsg:-0} )); ftr=$(( 0x${ftr:-0} ))
  { is_pow2 "$con" && is_pow2 "$rec" && { [ "$pmsg" -eq 0 ] || is_pow2 "$pmsg"; } \
    && { [ "$ftr" -eq 0 ] || is_pow2 "$ftr"; } \
    && [ $(( (size - con - pmsg - ftr) / rec )) -ge 2 ]; } || echo DT_ZONES
  if [ "$needpmsg" = 1 ] && [ "$pmsg" -le 0 ]; then echo DT_PMSG; fi
}

# check_kcfg <pmsg 0|1> <files...> -> one TAG per failed check
check_kcfg() {
  local needpmsg="$1" v; shift
  [ "$(kc_eff PSTORE_RAM "$@")" = y ] || echo KC_RAM
  [ "$(kc_eff PSTORE_CONSOLE "$@")" = y ] || echo KC_CONSOLE
  if [ "$needpmsg" = 1 ]; then [ "$(kc_eff PSTORE_PMSG "$@")" = y ] || echo KC_PMSG; fi
  { [ "$(kc_eff DETECT_HUNG_TASK "$@")" = y ] && [ "$(kc_eff BOOTPARAM_HUNG_TASK_PANIC "$@")" = y ]; } || echo KC_HUNG
  v="$(kc_eff DEFAULT_HUNG_TASK_TIMEOUT "$@")"
  case "$v" in ''|*[!0-9]*) echo KC_HUNGT ;; *) { [ "$v" -ge 120 ] && [ "$v" -le 600 ]; } || echo KC_HUNGT ;; esac
  { [ "$(kc_eff SOFTLOCKUP_DETECTOR "$@")" = y ] && [ "$(kc_eff BOOTPARAM_SOFTLOCKUP_PANIC "$@")" = y ]; } || echo KC_SOFT
  v="$(kc_eff PANIC_TIMEOUT "$@")"
  case "$v" in ''|*[!0-9]*) echo KC_PANICT ;; *) { [ "$v" -ge 1 ] && [ "$v" -le 30 ]; } || echo KC_PANICT ;; esac
  case "$(kc_eff PANIC_ON_OOPS "$@")" in y) echo KC_NOOOPS ;; esac
}

# check_overlay <root> -> one TAG per failed check
check_overlay() {
  local r="$1" u="$1/usr/lib/systemd/system/ga-pstore-collect.service" c st un
  [ -x "$r/usr/libexec/ga-pstore-collect" ] || echo OV_SCRIPT
  { [ -f "$u" ] \
    && grep -qE '^ExecStart=/usr/libexec/ga-pstore-collect' "$u" \
    && grep -E '^After=' "$u" | grep -q 'mnt-data.mount' \
    && grep -E '^After=' "$u" | grep -q 'ga-boot-check.service' \
    && ! grep -qE '^ConditionDirectoryNotEmpty' "$u" \
    && [ "$(readlink "$r/etc/systemd/system/sysinit.target.wants/ga-pstore-collect.service" 2>/dev/null)" = /usr/lib/systemd/system/ga-pstore-collect.service ]; } || echo OV_UNIT
  c="$(ls "$r"/usr/lib/systemd/pstore.conf.d/*.conf 2>/dev/null | sort)"
  st="$(cat $c 2>/dev/null | sed -n 's/^[[:space:]]*Storage[[:space:]]*=[[:space:]]*//p' | tail -1 | tr -d '[:space:]')"
  un="$(cat $c 2>/dev/null | sed -n 's/^[[:space:]]*Unlink[[:space:]]*=[[:space:]]*//p' | tail -1 | tr -d '[:space:]')"
  { [ "$st" = none ] && [ "$un" = no ]; } || echo OV_SYSTEMD
}

# ---- fixtures ---------------------------------------------------------------------
run_fixture() {   # <dir> -> tags (sorted, space-separated)
  local d="$1" cells=1 pmsg=0 kc=0 dt=0 ov=0 out=""
  [ -f "$d/PARAMS" ] && . "$d/PARAMS"
  [ "$dt" = 1 ] && out="$out $(check_dt "$cells" "$pmsg" "$d/ramoops.dts")"
  [ "$kc" = 1 ] && out="$out $(check_kcfg "$pmsg" "$d/kernel.config")"
  [ "$ov" = 1 ] && out="$out $(check_overlay "$d/overlay")"
  echo $out | tr ' ' '\n' | grep . | sort | tr '\n' ' ' | sed 's/ $//'
}
echo "fixtures:"
nf=0 np=0
for d in "$HERE"/must-fail/*/; do
  [ -d "$d" ] || continue; nf=$((nf + 1)); name="$(basename "$d")"
  want="$(cat "$d/EXPECT" 2>/dev/null)"; [ -n "$want" ] || die2 "must-fail/$name has no EXPECT"
  got="$(run_fixture "$d")"
  if [ "$got" = "$want" ]; then ok "must-fail $name flagged exactly: $got"; else bad "must-fail $name: expected '$want', got '${got:-nothing}'"; fi
done
for d in "$HERE"/must-pass/*/; do
  [ -d "$d" ] || continue; np=$((np + 1)); name="$(basename "$d")"
  got="$(run_fixture "$d")"
  if [ -z "$got" ]; then ok "must-pass $name clean"; else bad "must-pass $name flagged: $got"; fi
done
[ "$nf" -ge 12 ] || bad "only $nf must-fail fixtures (expected >= 12) - the gate would be unproven"
[ "$np" -ge 3 ] || bad "only $np must-pass fixtures (expected >= 3)"

# ---- the live tree ----------------------------------------------------------------
echo "live tree:"
IH_DIR="$ROOT/buildroot-ihost"; DS_DIR="$ROOT/buildroot-dsgw210"; OVL="$ROOT/buildroot-external/rootfs-overlay"
IH_KC="$IH_DIR/board/sonoff/ihost/kernel.config"; DS_KC="$DS_DIR/board/dusun/dsgw210/kernel.config"
IH_DEF="$IH_DIR/configs/ga_ihost_full_defconfig"; DS_DEF="$DS_DIR/configs/ga_dsgw210_defconfig"
[ -f "$DS_DEF" ] || DS_DEF="$(ls "$DS_DIR"/configs/*defconfig 2>/dev/null | head -1)"
for f in "$IH_KC" "$DS_KC" "$IH_DEF" "$DS_DEF" "$OVL/usr/libexec/ga-pstore-collect"; do [ -f "$f" ] || die2 "live file missing: $f"; done

# iHost effective chain = defconfig order: custom base config, then every fragment, in order
ih_chain=()
base="$(sed -n 's/^BR2_LINUX_KERNEL_CUSTOM_CONFIG_FILE="\(.*\)"/\1/p' "$IH_DEF")"
frags="$(sed -n 's/^BR2_LINUX_KERNEL_CONFIG_FRAGMENT_FILES="\(.*\)"/\1/p' "$IH_DEF")"
# The iHost kernel 6.18 fragments come from the HAOS submodule (like the DSGW-210's). Where it is checked
# out they take part in the chain; where it is not (the DSGW-210 case above), the GA kernel.config, last in
# the chain, sets every value explicitly and alone decides. A GA-owned file that is missing still fails.
haos_missing=0
for p in $base $frags; do
  q="$(echo "$p" | sed -e "s#\$(BR2_EXTERNAL_IHOST_PATH)#$IH_DIR#" -e "s#\$(BR2_EXTERNAL_HAOS_PATH)#$ROOT/haos/buildroot-external#")"
  if [ ! -f "$q" ] && [[ "$q" == "$ROOT/haos/"* ]]; then haos_missing=1; continue; fi
  ih_chain+=("$q")
done
[ "$haos_missing" = 0 ] || echo "  note  haos submodule not checked out: the iHost GA kernel.config alone decides (as for the DSGW-210)"
[ "${#ih_chain[@]}" -ge 2 ] || die2 "could not read the iHost kernel fragment chain from $IH_DEF"
for f in "${ih_chain[@]}"; do [ -f "$f" ] || die2 "iHost chain file missing: $f"; done
[ "${ih_chain[$((${#ih_chain[@]} - 1))]}" = "$IH_KC" ] && ok "iHost: GA kernel.config is the last fragment (KC_ORDER)" || bad "iHost KC_ORDER: GA kernel.config is not last in $IH_DEF"
dsfr="$(sed -n 's/^BR2_LINUX_KERNEL_CONFIG_FRAGMENT_FILES="\(.*\)"/\1/p' "$DS_DEF")"
[ "${dsfr##* }" = '$(BR2_EXTERNAL_DSGW210_PATH)/board/dusun/dsgw210/kernel.config' ] && ok "DSGW-210: GA kernel.config is the last fragment (KC_ORDER)" || bad "DSGW-210 KC_ORDER: GA kernel.config is not last in $DS_DEF"

t="$(check_kcfg 1 "${ih_chain[@]}" | sort | tr '\n' ' ')"; [ -z "$t" ] && ok "iHost kernel config effective: pstore + hang panic" || bad "iHost kernel config: $t"
# DSGW: the upstream haos fragments are a submodule (not checked out here); the GA fragment is
# last and sets every value explicitly, so it alone decides. PSTORE_PMSG not required there.
t="$(check_kcfg 0 "$DS_KC" | sort | tr '\n' ' ')"; [ -z "$t" ] && ok "DSGW-210 kernel config effective: pstore + hang panic" || bad "DSGW-210 kernel config: $t"

PATCH="$IH_DIR/board/sonoff/ihost/patches/linux/6.18.71/0006-rv1126-ihost-ramoops.patch"
EXPECTED="$ROOT/tests/ga_tests/build/reference/rv1126-sonoff-ihost.dtsi.expected"
DS_DTS="$DS_DIR/board/dusun/dsgw210/dts/rockchip/rk3328-dsgw210.dts"
for f in "$PATCH" "$EXPECTED" "$DS_DTS"; do [ -f "$f" ] || die2 "live file missing: $f"; done
dt_node "$PATCH" > "$W/ih.node"; dt_node "$EXPECTED" > "$W/ih.ref.node"; dt_node "$DS_DTS" > "$W/ds.node"
[ -s "$W/ih.node" ] || bad "iHost: no ramoops node in $(basename "$PATCH")"
t="$(check_dt 1 1 "$W/ih.node" | sort | tr '\n' ' ')"; [ -z "$t" ] && ok "iHost device tree node (0006 patch): region, zones, pmsg" || bad "iHost device tree node: $t"
cmp -s "$W/ih.node" "$W/ih.ref.node" && ok "iHost: the build-test reference dtsi carries the same node as the patch" || bad "iHost: patch 0006 and tests/ga_tests/build/reference/rv1126-sonoff-ihost.dtsi.expected differ"
t="$(check_dt 2 0 "$W/ds.node" | sort | tr '\n' ' ')"; [ -z "$t" ] && ok "DSGW-210 device tree node: region, zones" || bad "DSGW-210 device tree node: $t"
t="$(check_overlay "$OVL" | sort | tr '\n' ' ')"; [ -z "$t" ] && ok "overlay: collector script, unit, enable link, systemd-pstore silenced" || bad "overlay: $t"

# ---- behaviour: the live script ------------------------------------------------------
echo "behaviour:"
SCRIPT="$OVL/usr/libexec/ga-pstore-collect"
# case <name> <mutant-script> ... uses a fresh sandbox per case
sandbox() { S="$W/sb.$1"; rm -rf "$S"; mkdir -p "$S/pstore" "$S/data" "$S/bin"
  printf '#!/bin/sh\ncat > "%s/published"\n' "$S" > "$S/publish"; chmod +x "$S/publish"; }
mkrec() { printf '%s\n' "$2" > "$S/pstore/$1"; }
panic_text() { printf 'Panic#1 Part1\n<6>[    0.000000] Booting Linux\n<0>[   82.615175] Kernel panic - not syncing: sysrq triggered crash\n'; }
runit() {   # <script> [extra env...] -> stdout in $S/out, rc in $S/rc
  local sc="$1"; shift
  env PATH="$S/bin:$PATH" GA_PSTORE_SRC="$S/pstore" GA_PSTORE_DEST="$S/data/pstore" GA_PSTORE_STATUS="$S/status.json" \
      GA_PSTORE_VERDICT="$S/verdict" GA_PSTORE_UNCLEAN_FILE="$S/unclean" GA_PSTORE_PUBLISH="$S/publish" \
      GA_PSTORE_MIN_FREE_KB=1 GA_PSTORE_BOOT_ID=0123456789abcdef GA_PSTORE_NOW="2026-12-02 11:00:00" "$@" sh "$sc" > "$S/out" 2>&1
  echo $? > "$S/rc"
}
nfiles() { find "$1" -type f 2>/dev/null | wc -l | tr -d ' '; }

b1() { # B1 panic record archived
  sandbox "$2"; mkrec dmesg-ramoops-0 "$(panic_text)"; mkrec console-ramoops-0 "console text"
  runit "$1"
  [ "$(cat "$S/rc")" = 0 ] && [ "$(nfiles "$S/pstore")" = 0 ] && [ "$(nfiles "$S/data/pstore")" = 2 ] \
    && grep -q '^<4>ga-pstore-collect: .*sysrq triggered crash' "$S/out" \
    && grep -q '"state":"archived"' "$S/status.json" && grep -q 'reason=Panic#1 Part1: Kernel panic' "$S/published"
}
b2() { # B2 clean boot: console record only, drained, nothing archived, no warning
  sandbox "$2"; mkrec console-ramoops-0 "console text of a clean boot"
  runit "$1"
  [ "$(cat "$S/rc")" = 0 ] && [ "$(nfiles "$S/pstore")" = 0 ] && [ ! -e "$S/data/pstore" ] \
    && ! grep -q '^<[0-4]>' "$S/out" && grep -q '"state":"drained"' "$S/status.json"
}
b3() { # B3 unclean boot, no panic record: console + pmsg archived, warning
  sandbox "$2"; mkrec console-ramoops-0 "console tail of a hang"; mkrec pmsg-ramoops-0 "ga-storage-watchdog: STORAGE DEAD"; : > "$S/unclean"
  runit "$1"
  [ "$(nfiles "$S/pstore")" = 0 ] && [ "$(nfiles "$S/data/pstore")" = 2 ] && grep -q '^<4>ga-pstore-collect: .*no panic record' "$S/out"
}
b4() { sandbox "$2"; runit "$1"; [ "$(cat "$S/rc")" = 0 ] && ! grep -q '^<[0-4]>' "$S/out" && grep -q '"state":"empty"' "$S/status.json"; }
b5() { sandbox "$2"; rmdir "$S/pstore"; runit "$1"; [ "$(cat "$S/rc")" = 0 ] && grep -q '"state":"absent"' "$S/status.json"; }
b6() { # copy fails -> record stays, loud
  sandbox "$2"; mkrec dmesg-ramoops-0 "$(panic_text)"
  printf '#!/bin/sh\nexit 1\n' > "$S/bin/cp"; chmod +x "$S/bin/cp"
  runit "$1"
  [ "$(cat "$S/rc")" = 0 ] && [ "$(nfiles "$S/pstore")" = 1 ] && grep -q '^<3>ga-pstore-collect: ' "$S/out"
}
b7() { # copy truncates (exit 0!) -> record stays
  sandbox "$2"; mkrec dmesg-ramoops-0 "$(panic_text)"
  printf '#!/bin/sh\nhead -c 10 "$1" > "$2"\nexit 0\n' > "$S/bin/cp"; chmod +x "$S/bin/cp"
  runit "$1"
  [ "$(nfiles "$S/pstore")" = 1 ] && grep -q '^<3>ga-pstore-collect: ' "$S/out"
}
b8() { # data partition full -> record stays, loud
  sandbox "$2"; mkrec dmesg-ramoops-0 "$(panic_text)"
  runit "$1" GA_PSTORE_MIN_FREE_KB=999999999999
  [ "$(nfiles "$S/pstore")" = 1 ] && grep -q '^<3>ga-pstore-collect: PSTORE RECORDS KEPT IN RAM' "$S/out"
}
b9() { # retention: 13 old archives + this one -> 10
  sandbox "$2"; mkrec dmesg-ramoops-0 "$(panic_text)"
  i=0; while [ $i -lt 13 ]; do mkdir -p "$S/data/pstore/2026010$((i % 9 + 1))T0000$(printf '%02d' $i)Z-aaaaaaaa"; : > "$S/data/pstore/2026010$((i % 9 + 1))T0000$(printf '%02d' $i)Z-aaaaaaaa/x"; i=$((i + 1)); done
  runit "$1"
  [ "$(ls -1d "$S/data/pstore"/*/ | wc -l | tr -d ' ')" = 10 ]
}
for c in b1:"B1 panic record archived, pstore emptied, warning names the panic" b2:"B2 clean boot drains silently" \
         b3:"B3 unclean boot without panic archives console+pmsg and warns" b4:"B4 empty pstore is quiet" \
         b5:"B5 no pstore at all exits 0" b6:"B6 failed copy keeps the record and is loud" \
         b7:"B7 truncating copy keeps the record" b8:"B8 full data partition keeps the record and is loud" \
         b9:"B9 retention keeps 10 archives"; do
  fn="${c%%:*}"; msg="${c#*:}"
  if "$fn" "$SCRIPT" "$fn"; then ok "$msg"; else bad "$msg"; echo "        output: $(head -3 "$S/out" 2>/dev/null | tr '\n' '|')"; fi
done

# ---- red proof: mutants of the live script, each caught by its own case ---------------
echo "mutants:"
mutant() { # <name> <expected-failing-case> <sed-expr>
  local name="$1" case_="$2" expr="$3" m="$W/mutant.$1.sh"
  sed "$expr" "$SCRIPT" > "$m"
  if cmp -s "$m" "$SCRIPT"; then bad "$name: the mutation did not change the script (stale pattern)"; return; fi
  if "$case_" "$m" "m_$name"; then bad "$name: NOT caught by $case_ (the guard is unproven)"; else ok "$name caught by $case_"; fi
}
mutant M1-no-size-check b7 's/ && \[ "\$(wc -c < "\$dir\/\$b" 2>\/dev\/null | tr -d '"'"' '"'"')" = "\$want" \]//'
mutant M2-always-archive b2 's/if \[ "\$has_dmesg" -eq 0 \] && \[ "\$unclean" -eq 0 \]; then/if false; then/'
mutant M3-warning-demoted b1 's/^logw() { echo "<4>/logw() { echo "<6>/'
mutant M4-no-retention b9 's/^KEEP=10 /KEEP=100000 /'
mutant M5-delete-before-copy b6 's/    if cp "\$f" "\$dir\/\$b" 2>\/dev\/null \&\& /    rm -f "$f"; if cp "$f" "$dir\/$b" 2>\/dev\/null \&\& /'

echo "---"
echo "pstore_ramoops: $pass passed, $fail failed ($nf must-fail, $np must-pass fixtures)"
[ "$pass" -gt 0 ] || { echo "ERROR: inspected nothing" >&2; exit 2; }
[ "$fail" -eq 0 ]
