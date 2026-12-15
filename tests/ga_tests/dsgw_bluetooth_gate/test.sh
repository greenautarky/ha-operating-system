#!/bin/sh
# DSGW-210 ga-bluetooth-gate: the EFR32 Bluetooth NCP is OFF by default (unpowered, in
# reset), powered only by the fleet flag or the /mnt/boot marker, probed with a BGAPI
# system_hello, and a radio that does not answer is reported LOUDLY.
# Host test: the REAL gate against a stub sysfs GPIO tree and a stub probe.
set -u
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
OVL="$ROOT/buildroot-dsgw210/board/dusun/dsgw210/rootfs-overlay"
SUBJ="$OVL/usr/libexec/ga-bluetooth-gate"
UNIT="$OVL/etc/systemd/system/ga-bluetooth.service"
SETUP="$OVL/usr/bin/dsgw210-radio-gpio-setup.sh"
[ -s "$SUBJ" ] || { echo "FATAL: $SUBJ missing"; exit 1; }
WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT
pass=0; fail=0
PASS() { echo "  PASS  $1"; pass=$((pass+1)); }
FAIL() { echo "  FAIL  $1 ($2)"; fail=$((fail+1)); }
GM="$WORK/data/apps/data/99f1cad4_ga_manager"
setup() {
    rm -rf "$WORK/gpio" "$WORK/data" "$WORK/marker" "$WORK/status.json" "$WORK/stage" "$WORK/probe.log"
    mkdir -p "$WORK/gpio" "$GM"; : > "$WORK/gpio/export"
    for n in 80 101; do mkdir -p "$WORK/gpio/gpio$n"; echo 1 > "$WORK/gpio/gpio$n/value"; : > "$WORK/gpio/gpio$n/direction"; done
    printf '#!/bin/sh\necho called >> "%s"\nprintf "%%s" "${BT_REPLY:-}"\n' "$WORK/probe.log" > "$WORK/probe"; chmod +x "$WORK/probe"
}
run() {
    GA_BT_GPIO_DIR="$WORK/gpio" GA_BT_PROBE="$WORK/probe" GA_BT_BOOT_MARKER="$WORK/marker" GA_GM_DATA_DIR="$GM" \
    GA_BT_STATUS="$WORK/status.json" GA_SHARE_PUBLISH="$ROOT/buildroot-external/rootfs-overlay/usr/libexec/ga-share-publish" \
    GA_SHARE_STAGE_DIR="$WORK/stage" GA_BT_STEP_S=0 GA_BT_LOG_STDERR=1 sh "$SUBJ" > "$WORK/out" 2>&1
    echo $? > "$WORK/rc"
}
val() { tr -d '\n' < "$WORK/gpio/gpio$1/value"; }
js() { jq -r "$1" "$WORK/status.json" 2>/dev/null; }
rc() { cat "$WORK/rc"; }
HELLO=" 20 02 01 00 00 00 "
echo "=== DSGW ga-bluetooth-gate ==="
setup; run
[ "$(rc)" = 0 ] && [ "$(js .enabled)" = false ] && [ "$(val 80)$(val 101)" = 00 ] && [ ! -e "$WORK/probe.log" ] \
  && PASS "BT-01 default OFF: GPIOs 80/101 driven low (were high), no probe, status enabled=false" || FAIL "BT-01 default off" "rc=$(rc) gpio=$(val 80)$(val 101) $(cat "$WORK/status.json" 2>&1)"
setup; : > "$WORK/marker"; BT_REPLY="$HELLO" run
[ "$(rc)" = 0 ] && [ "$(js .enabled)" = true ] && [ "$(js .source)" = manual ] && [ "$(js .radio_answers)" = true ] && [ "$(val 101)$(val 80)" = 11 ] \
  && PASS "BT-02 boot marker: power + reset released, system_hello answered, source=manual" || FAIL "BT-02 marker" "rc=$(rc) $(cat "$WORK/out") $(cat "$WORK/status.json" 2>&1)"
setup; : > "$GM/ga-bluetooth-enabled"; BT_REPLY="$HELLO" run
[ "$(js .source)" = config ] && [ "$(js .config_enabled)" = true ] && PASS "BT-03 fleet flag in ga_manager's data dir enables it (source=config)" || FAIL "BT-03 fleet" "$(cat "$WORK/status.json" 2>&1)"
setup; : > "$WORK/marker"; BT_REPLY="" run
[ "$(rc)" = 1 ] && [ "$(js .radio_answers)" = false ] && grep -q "does not answer" "$WORK/out" \
  && PASS "BT-04 enabled but silent radio: exit 1, radio_answers=false, loud warning" || FAIL "BT-04 silent" "rc=$(rc) $(cat "$WORK/out")"
setup; : > "$WORK/real-flag"; ln -s "$WORK/real-flag" "$GM/ga-bluetooth-enabled"; run
[ "$(js .enabled)" = false ] && [ "$(val 80)$(val 101)" = 00 ] && PASS "BT-05 a symlinked fleet flag is NOT an enable source" || FAIL "BT-05 symlink" "$(cat "$WORK/status.json" 2>&1)"
setup; mkdir -p "$WORK/data/share"; : > "$WORK/data/share/ga-bluetooth-enabled"; run
[ "$(js .enabled)" = false ] && PASS "BT-06 a flag in /share is NOT an enable source (any add-on can write /share)" || FAIL "BT-06 share" "$(cat "$WORK/status.json" 2>&1)"
setup; run
for k in schema_version enabled source mode config_enabled manual_enabled module_loaded hci_present bluetoothd_active; do
  [ "$(js "has(\"$k\")")" = true ] || { FAIL "BT-07 status key $k (ga_manager reads the iHost schema)" "$(cat "$WORK/status.json")"; k=x; break; }
done
[ "$k" != x ] && [ "$(js .schema_version)" = 2 ] && PASS "BT-07 status carries every iHost schema-2 key (ga_manager's ga.bluetooth reader)"
grep -qE '^export_low 80\b' "$SETUP" && grep -qE '^export_low 101\b' "$SETUP" && ! grep -qE '^export_high (80|101)\b' "$SETUP" \
  && PASS "BT-08 boot GPIO setup holds BT off (80/101 low, never high)" || FAIL "BT-08 setup" "$(grep -nE '(80|101)\b' "$SETUP")"
grep -qx 'RequiresMountsFor=/mnt/data /mnt/boot' "$UNIT" && grep -q '^After=dsgw210-radio-gpio.service' "$UNIT" \
  && [ "$(readlink "$OVL/etc/systemd/system/multi-user.target.wants/ga-bluetooth.service")" = ../ga-bluetooth.service ] \
  && PASS "BT-09 unit after the GPIO setup, waits for /mnt/data + /mnt/boot, enabled" || FAIL "BT-09 unit" "$(cat "$UNIT")"
echo ""
echo "Results: $pass passed, $fail failed"
exit "$fail"
