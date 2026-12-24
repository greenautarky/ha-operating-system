#!/bin/sh
# wifi_watchdog - the LIVE ga-wifi-watchdog escalation (reload, then reboot) against a stub ga-recover (Odoo #2112).
# The script keeps its state in absolute paths; the test runs a copy with those literals moved into a scratch dir
# (the same way the gates of #1351 do) and asserts the copy differs from the live file only there.
set -u
ROOT="${GA_REPO:-$(cd "$(dirname "$0")/../../.." && pwd)}"; WD="$ROOT/buildroot-external/rootfs-overlay/usr/sbin/ga-wifi-watchdog"
[ -f "$WD" ] || { echo "FAIL: $WD missing"; exit 1; }
W="$(mktemp -d -t wifi-wd-XXXXXX)" || exit 1; trap 'rm -rf "${W:?}"' EXIT
B="$W/bin"; mkdir -p "$B" "$W/run" "$W/net/wlan0" "$W/share"
sed -e "s#/sys/class/net/#$W/net/#g" -e "s#/proc/net/wireless#$W/wireless#g" -e "s#/run/ga-wifi-watchdog#$W/run/ga-wifi-watchdog#g" \
    -e "s#/mnt/data/supervisor/share#$W/share#g" -e "s#/usr/libexec/ga-share-publish#$W/publish#g" "$WD" > "$W/wd"
[ "$(grep -c "$W" "$W/wd")" -ge 6 ] && ! grep -q '"/run/ga-wifi' "$W/wd" || { echo "FAIL: the literals of ga-wifi-watchdog moved"; exit 1; }
printf '#!/bin/sh\ncat >/dev/null\n' > "$W/publish"
printf '#!/bin/sh\necho "default via 192.0.2.1 dev wlan0 proto dhcp"\n' > "$B/ip"
printf '#!/bin/sh\nn=$(cat "%s/errs"); i=0; while [ $i -lt $n ]; do echo "rtw_8723ds mmc1:0001:1: failed to get tx report from firmware"; i=$((i+1)); done\n' "$W" > "$B/dmesg"
for c in iw journalctl nmcli; do printf '#!/bin/sh\nexit 0\n' > "$B/$c"; done
printf '#!/bin/sh\necho "$*" >> "%s/calls"; exit "$(cat "%s/rc" 2>/dev/null || echo 0)"\n' "$W" "$W" > "$W/recover"
chmod +x "$B"/* "$W/publish" "$W/recover" "$W/wd"
printf 'wlan0: 0000   66.  -44.  -256        0      0      0      0      0        0\n' > "$W/wireless"
pass=0; fail=0; chk() { if eval "$2"; then pass=$((pass+1)); echo "  PASS  $1"; else fail=$((fail+1)); echo "  FAIL  $1 (calls: $(tr '\n' '|' < "$W/calls" | cut -c1-200))"; fi; }
new() { rm -f "$W/calls" "$W/rc" "$W/run/"*; : > "$W/calls"; echo 0 > "$W/errs"; echo 0 > "$W/rc"; }
tick() {   # degraded: 40 new tx errors per tick; healthy: no new errors
    [ "$1" = bad ] && echo $(( $(cat "$W/errs") + 40 )) > "$W/errs"
    PATH="$B:$PATH" GA_RECOVER="$W/recover" sh "$W/wd" >> "$W/out" 2>&1
}
n() { grep -c "$1" "$W/calls"; }
new; tick ok
tick bad; chk "WW-01 one degraded check: nothing yet (needs two in a row)" '[ ! -s "$W/calls" ]'
tick bad; chk "WW-02 second degraded check: the driver reload is asked" '[ "$(n wifi-driver)" = 1 ] && [ "$(n reboot)" = 0 ] && [ -f "$W/run/ga-wifi-watchdog.reloaded" ]'
tick bad; chk "WW-03 still degraded after the reload: the reboot is asked at once" '[ "$(n "act wifi-watchdog reboot")" = 1 ]'
tick ok; chk "WW-04 a healthy check clears the mark" '[ ! -e "$W/run/ga-wifi-watchdog.reloaded" ]'
new; echo 3 > "$W/rc"; tick ok; tick bad; tick bad
chk "WW-05 the reload is HELD (exit 3): no mark" '[ "$(n wifi-driver)" = 1 ] && [ ! -e "$W/run/ga-wifi-watchdog.reloaded" ]'
tick bad; tick bad
chk "WW-06 ... so no reboot is asked, the reload is asked again" '[ "$(n "act wifi-watchdog reboot")" = 0 ] && [ "$(n wifi-driver)" -ge 2 ]'
echo 0 > "$W/rc"; tick bad; tick bad
chk "WW-07 once the reload is done (exit 0) the mark is set and the next degraded check asks for the reboot" '[ -e "$W/run/ga-wifi-watchdog.reloaded" ] && { tick bad; [ "$(n "act wifi-watchdog reboot")" = 1 ]; }'
new; echo 1 > "$W/rc"; tick ok; tick bad; tick bad
chk "WW-08 the reload was tried and failed (exit 1): the mark is set" '[ -e "$W/run/ga-wifi-watchdog.reloaded" ]'
echo "$((pass+fail)) checks, $fail failed"; [ $((pass+fail)) -eq 8 ] || exit 1; [ "$fail" = 0 ]
