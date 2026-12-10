#!/bin/sh
# power_loss - the DSGW-210 shuts down when input power is lost (Odoo #2274).
# Drives the LIVE dsgw210-power-loss with stub dsgw-led/systemctl. The stub `sleep`
# feeds one charger reading per loop and ends the run after the last one.
# The last cases are mutants of the live script: each must break its own case.
set -u
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"; B="$ROOT/buildroot-dsgw210/board/dusun/dsgw210"
LIVE="$B/rootfs-overlay/usr/libexec/dsgw210-power-loss"; SH="${GA_T_SHELL:-sh}"
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT; pass=0; fail=0
ok() { pass=$((pass+1)); echo "  PASS  $1"; }
no() { fail=$((fail+1)); echo "  FAIL  $1"; [ -f "$W/out" ] && sed 's/^/          /' "$W/out" "$W/calls"; return 0; }
[ -s "$LIVE" ] || { echo "FATAL: $LIVE missing"; exit 1; }

mkdir -p "$W/bin"
cat > "$W/bin/dsgw-led" <<'X'
#!/bin/sh
echo "led $*" >> "$W/calls"; exit "${LED_RC:-0}"
X
cat > "$W/bin/systemctl" <<'X'
#!/bin/sh
echo "systemctl $* param=$(cat "$W/param" 2>/dev/null) $(tr '\n' ' ' < "$W/sysrq")$(cut -d' ' -f4 "$W/mounts")" >> "$W/calls"
case "$*" in
stop*) exit "${MARKER_RC:-0}" ;;
"poweroff --force --force") [ "${FORCE_RC:-0}" = 0 ] || exit 1 ;;
esac
kill "$(cat "$W/pid")"; exit 0
X
cat > "$W/bin/sleep" <<'X'
#!/bin/sh
if [ "$1" = 0.2 ]; then # waiting for the read-only remount
	echo x >> "$W/waits"; [ "${NORO:-0}" = 1 ] || [ "$(wc -l < "$W/waits")" -lt 3 ] || echo "/dev/d /mnt/data ext4 ro,relatime 0 0" > "$W/mounts"
	exit 0
fi
next="$(head -n1 "$W/seq")"; sed -i 1d "$W/seq"
case "$next" in
"") kill "$(cat "$W/pid")" ;;
gone) rm -f "$W/online" ;;
*) echo "$next" > "$W/online" ;;
esac
X
chmod +x "$W/bin"/*; export W
run() { # run <script> <first reading> <following readings...>
	s="$1"; first="$2"; shift 2; : > "$W/calls"; rm -f "$W/online"
	[ "${NOPARAM:-0}" = 1 ] && P="$W/nodir/param" || { P="$W/param"; echo 0 > "$P"; }
	[ "$first" = gone ] || echo "$first" > "$W/online"
	rm -f "$W/sysrq"; : > "$W/sysrq"; : > "$W/waits"; echo "/dev/d /mnt/data ext4 rw,relatime 0 0" > "$W/mounts"
	: > "$W/seq"; for r in "$@"; do echo "$r" >> "$W/seq"; done
	# shellcheck disable=SC2016  # expanded by the inner shell
	PATH="$W/bin:$PATH" DSGW_PL_ONLINE="$W/online" DSGW_PL_PARAM="$P" \
		DSGW_PL_SLEEP="$W/bin/sleep" DSGW_PL_SYSRQ="$W/sysrq" DSGW_PL_MOUNTS="$W/mounts" \
		timeout 20 $SH -c 'echo $$ > "$W/pid"; exec '"$SH"' "$0"' "$s" > "$W/out" 2>&1
	[ $? -ne 124 ] || echo "TIMEOUT" >> "$W/calls"; }
off() { grep -q '^systemctl poweroff --force --force param=. u ro,relatime$' "$W/calls"; }
quiet() { [ ! -s "$W/calls" ]; }

c01() { run "$1" 1 0 0 0 0; 
	[ "$(cat "$W/calls")" = "$(printf 'led hold Solid Red\nsystemctl stop ga-crash-marker.service param=1 rw,relatime\nsystemctl poweroff --force --force param=1 u ro,relatime')" ]; }
c02() { run "$1" 1 0 1 0 1 1 0 1; quiet; }
c03() { run "$1" gone gone gone gone gone; quiet && [ "$(grep -c 'NOT detected' "$W/out")" = 1 ]; }
c04() { LED_RC=3; export LED_RC; run "$1" 0 0 0 0; unset LED_RC; off && grep -q 'LED not set' "$W/out"; }
c05() { NOPARAM=1; run "$1" 0 0 0 0; NOPARAM=0; grep -q '^systemctl poweroff --force --force' "$W/calls" && grep -q 'the unit stays off' "$W/out"; }
c06() { run "$1" 0 0 0 0; off; }
c07() { run "$1" gone gone 1 0 0 0 0; off && grep -q 'readable again' "$W/out"; }
c08() { MARKER_RC=1; export MARKER_RC; run "$1" 0 0 0 0; unset MARKER_RC; off && grep -q 'marker not removed' "$W/out"; }
c09() { FORCE_RC=1; export FORCE_RC; run "$1" 0 0 0 0; unset FORCE_RC; grep -q '^systemctl poweroff param=' "$W/calls"; }
c16() { NORO=1; export NORO; run "$1" 0 0 0 0; unset NORO; grep -q '^systemctl poweroff --force --force param=1 u rw' "$W/calls" && grep -q 'still writable' "$W/out"; }
t() { if "$1" "$LIVE"; then ok "$2"; else no "$2"; fi; }

echo ""; echo "=== power_loss: battery as a short buffer ($SH) ==="
t c01 "PL-01 power lost: LED red, restart flag, crash marker removed, filesystems read-only, then forced poweroff"
t c02 "PL-02 single readings without power: nothing happens"
t c03 "PL-03 unreadable charger: no shutdown, one loud line"
t c04 "PL-04 a failing LED does not stop the shutdown"
t c05 "PL-05 a missing kernel parameter does not stop the shutdown, and is loud"
t c06 "PL-06 started without input power: shuts down"
t c07 "PL-07 the charger appears late: detection works from then on"
t c08 "PL-08 a stuck crash marker does not stop the shutdown"
t c09 "PL-09 forced poweroff refused: falls back to the normal one"
t c16 "PL-16 a filesystem that stays writable does not stop the shutdown, and is loud"

mut() { # mut <case> <sed-expr> <text>
	sed "$2" "$LIVE" > "$W/mut"; cmp -s "$LIVE" "$W/mut" && { no "$3 (mutation had no effect)"; return; }
	if "$1" "$W/mut"; then no "$3 (mutant NOT caught)"; else ok "$3"; fi; }
mut c01 '/echo 1 > "\$PARAM"/d' "PL-10 mutant: restart flag not set -> PL-01 red"
mut c01 's/hold "Solid Red"/set "Solid Red"/' "PL-11 mutant: LED not held -> PL-01 red"
mut c02 's/^CONFIRM=2/CONFIRM=1/' "PL-12 mutant: no confirmation -> PL-02 red"
mut c03 's/^\t\*)\tlost=0/\t*)\tlost=$((lost + 1))/' "PL-13 mutant: unreadable counts as lost -> PL-03 red"
mut c01 's/ && echo u > "$SYSRQ"//' "PL-14 mutant: filesystems not made read-only -> PL-01 red"
mut c16 '/still writable/d' "PL-17 mutant: silent about a writable filesystem -> PL-16 red"
mut c01 '/ga-crash-marker.service/d' "PL-15 mutant: crash marker left behind -> PL-01 red"

# The parts that only work together: patch, device tree, service.
rm -f "$W/out"; : > "$W/calls"; PATCH="$(ls "$B"/patches/linux/0008-*.patch 2>/dev/null)"
DTS="$B/dts/rockchip/rk3328-dsgw210.dts"; U="$B/rootfs-overlay/usr/lib/systemd/system"
if [ -n "$PATCH" ] && grep -q '"ti,battery-off-on-poweroff"' "$PATCH" && grep -qE '^[[:space:]]*ti,battery-off-on-poweroff;' "$DTS"
then ok "PL-20 the device tree sets the property the driver patch reads"; else no "PL-20 driver patch and device tree disagree"; fi
if grep -q '^+static bool power_loss_shutdown;' "$PATCH" && grep -q '/bq25890_charger/parameters/power_loss_shutdown' "$LIVE"
then ok "PL-21 the script sets the parameter the driver patch defines"; else no "PL-21 parameter name differs"; fi
if grep -q 'SYS_OFF_PRIO_HIGH + 1' "$PATCH" && grep -q 'F_BATFET_DLY, 0)' "$PATCH"; then ok "PL-22 the battery handler runs before the PMIC and cuts without delay"; else no "PL-22 handler priority"; fi
if [ "$(readlink "$U/multi-user.target.wants/dsgw210-power-loss.service")" = ../dsgw210-power-loss.service ] &&
   grep -q '^ExecStart=/usr/libexec/dsgw210-power-loss$' "$U/dsgw210-power-loss.service" && [ -x "$LIVE" ]
then ok "PL-23 the service is enabled and starts the script"; else no "PL-23 service wiring"; fi
echo ""; echo "power_loss: $pass passed, $fail failed"
echo "{\"suite\":\"power_loss\",\"pass\":$pass,\"fail\":$fail,\"skip\":0}"
[ "$fail" -eq 0 ] && [ "$pass" -eq 21 ]
