#!/bin/sh
# link_repair — the ladder's last rung, ga-recover and ga-watchdog-log together (Odoo #2112).
#
# The three LIVE scripts run minute by minute (ladder every 2 min) against one
# simulated device: NetworkManager, radio, cable, driver, clock, reboot. Only
# those seams are stubs. GA_REPO points it at another tree (red proof).
. "$(dirname "$0")/device.sh"

# ---- cases --------------------------------------------------------------------
echo "== Wi-Fi"
new; : > "$S/reload_heals"; run 120
chk "LR-01 hung driver: one reload after 15 min, online, no reboot" '[ "$(n RELOAD)" = 1 ] && [ "$(at RELOAD)" -ge 15 ] && [ "$(at RELOAD)" -le 26 ] && [ "$(n REBOOT)" = 0 ] && [ -s "$S/route" ]'
chk "LR-12 the action is in the journal at warning" 'grep -q "^<4>ga-recover: uplink-ladder: wifi-driver" "$S/out"'
chk "LR-02 logged: what was done and that it helped" '[ "$(log)" = "1 uplink-ladder wifi-driver wifi;2 of 1 ok" ]'
new; : > "$S/reboot_heals"; run 120
chk "LR-03 the reload does not help: one reboot, then online" '[ "$(n RELOAD)" = 1 ] && [ "$(n REBOOT)" = 1 ] && [ -s "$S/route" ]'
chk "LR-04 the reboot is logged before it happens, its result after it" '[ "$(log)" = "1 uplink-ladder wifi-driver wifi;2 of 1 failed;3 uplink-ladder reboot device;4 of 3 ok" ]'
new; : > "$S/reload_heals"; run 26; rm "$S/reload_heals" "$S/radio_ok"; : > "$S/route"; : > "$S/active"; echo none > "$S/conn"; run 44
chk "LR-13 stuck again soon after a repair: the reload waits its 30 min, and no reboot without it" '[ "$(n RELOAD)" = 2 ] && [ "$(n REBOOT)" = 1 ] && [ "$(grep -E "RELOAD|REBOOT" "$S/ev" | cut -d: -f2 | tr "\n" " ")" = "RELOAD RELOAD REBOOT " ]'
chk "LR-14 ... and waiting is said once, not on every tick" '[ "$(grep -c "wifi-driver held" "$S/out")" = 1 ]'
new; : > "$S/radio_ok"; run 60
chk "LR-05 the ladder can connect by itself: no repair" '[ "$(n "RELOAD|REBOOT|link:")" = 0 ] && [ -s "$S/route" ]'
new; run 8640 10
chk "LR-06 nothing helps for 6 days: 3 reboots, never more; reloads go on" '[ "$(n REBOOT)" = 3 ] && [ "$(n RELOAD)" -ge 8 ]'
new; echo Neighbour > "$S/scan"; run 1440 10
chk "LR-07 router off for a day: nothing" '[ "$(n "RELOAD|REBOOT|link:")" = 0 ]'
new; : > "$S/scan"; run 60
chk "LR-08 the radio hears nothing: reload, reboot" '[ "$(n RELOAD)" -ge 1 ] && [ "$(n REBOOT)" = 1 ]'
new; echo disabled > "$S/radio"; run 120
chk "LR-09 Wi-Fi switched off: nothing" '[ "$(n "RELOAD|REBOOT")" = 0 ]'
new; chip rtw88_8821cs; : > "$S/reload_heals"; run 60
chk "LR-10 DSGW-210: its own driver is reloaded" '[ "$(n "RELOAD:rtw88_8821cs$")" = 1 ] && [ "$(n RELOAD)" = 1 ]'
new; : > "$S/reload_heals"; : > "$S/prof"; i=0
while [ $i -lt 43 ]; do echo "u-old$i|Supervisor wlan0|802-11-wireless|yes|0|$i|Old Net $i" >> "$S/prof"; i=$((i+1)); done
echo "u-right|Supervisor wlan0|802-11-wireless|yes|0|999|Home Net" >> "$S/prof"; run 60
chk "LR-11 43 leftover profiles with one name: the right uuid is connected" 'grep -q "^u-right:" "$S/active"'

echo "== Ethernet"
new; echo Neighbour > "$S/scan"; : > "$S/eth_ok"; run 1440 10
chk "LR-20 Ethernet NOT enabled, cable in, a day offline: never touched" '[ "$(n "link:|up:u-eth")" = 0 ] && grep -q "^u-eth|.*|no|" "$S/prof"'
chk "LR-24 ... and the ladder does not even ask for it" '! grep -q eth-relink "$S/out"'
new; echo Neighbour > "$S/scan"; : > "$S/out"; echo 0 > "$S/min"; echo "300.5 1" > "$S/uptime"; echo 1800000000 > "$S/clock"; live "$OV/libexec/ga-recover" act uplink-ladder eth-relink "test" u-eth
chk "LR-25 ga-recover itself refuses Ethernet that is not enabled" '[ "$(n "link:|up:")" = 0 ] && grep -q "held: Ethernet is not enabled" "$S/out"'
new; eth_enabled; echo Neighbour > "$S/scan"; run 60
chk "LR-21 Ethernet enabled and cable in: link down, then up; no reboot" '[ "$(n link:eth0-down)" = 1 ] && [ "$(grep link: "$S/ev" | tail -n 1 | cut -d: -f3)" = eth0-up ] && [ "$(n REBOOT)" = 0 ]'
new; eth_enabled; echo Neighbour > "$S/scan"; echo 0 > "$S/net/eth0/carrier"; run 120
chk "LR-22 no cable: nothing" '[ "$(n "link:|RELOAD|REBOOT")" = 0 ]'
new; ETHIF=end0; mv "$S/net/eth0" "$S/net/end0"; echo 'GA_ETH_IFACE=end0' > "$S/board.conf"; eth_enabled; echo Neighbour > "$S/scan"; run 60
chk "LR-23 DSGW-210: the port is end0" '[ "$(n link:end0-down)" = 1 ] && [ "$(n link:eth0)" = 0 ]'

echo "== connected, but no internet"
new; : > "$S/radio_ok"; echo limited > "$S/internet"; run 24
chk "LR-30 short outage behind the router: nothing" '[ "$(n "RELOAD|REBOOT|link:")" = 0 ] && [ -z "$(log)" ]'
a=$(n up:u-home); run 336
chk "LR-31 after 30 min one soft reconnect, only one in 6 h" '[ $(( $(n up:u-home) - a )) = 1 ] && [ "$(log)" = "1 uplink-ladder reconnect wifi" ]'
run 1080 10
chk "LR-32 for a day: every 6 h, never a reload or a reboot" '[ $(( $(n up:u-home) - a )) = 4 ] && [ "$(n "RELOAD|REBOOT|link:")" = 0 ]'

echo "== limits and side effects"
new; echo activating > "$S/ota"; run 120
chk "LR-40 OS install running: nothing" '[ "$(n "RELOAD|REBOOT")" = 0 ]'
new; echo GA_RECOVER_REBOOT=0 > "$S/data/ga-services.conf"; run 120
chk "LR-41 reboot off in the config: reload yes, reboot no" '[ "$(n RELOAD)" = 1 ] && [ "$(n REBOOT)" = 0 ]'
new; : > "$S/gm/ga-no-auto-reboot"; run 120
chk "LR-42 reboot off by the fleet-manager's marker" '[ "$(n RELOAD)" = 1 ] && [ "$(n REBOOT)" = 0 ]'
new; : > "$S/data/wdlog"; : > "$S/reload_heals"; run 60
chk "LR-43 the log cannot be written: the repair still happens" '[ "$(n RELOAD)" = 1 ] && [ -s "$S/route" ]'
new; mkdir "$S/data/.ga-wifi-recover-reboots"; run 120
chk "LR-44 the reboot record cannot be written: no reboot" '[ "$(n RELOAD)" = 1 ] && [ "$(n REBOOT)" = 0 ]'
new; : > "$S/radio_ok"; echo limited > "$S/internet"; echo "u-stick|GA-1234|802-11-wireless|yes|-10|50|GA-1234" >> "$S/prof"; echo GA-1234 >> "$S/scan"; run 8   # parked on the second bad tick
cp -r "$S/data/ga-uplink.d/parked" "$S/before"; live "$OV/libexec/ga-recover" act uplink-ladder wifi-driver "test" u-stick
chk "LR-45 a parked profile: the driver reload leaves its record untouched" '[ -n "$(ls "$S/before")" ] && [ "$(n RELOAD)" = 1 ] && diff -r "$S/before" "$S/data/ga-uplink.d/parked"'
boot; run 2
chk "LR-46 ... and after a reboot it may connect again" '! grep -q "wireless|no|" "$S/prof"'
new; : > "$S/radio_ok"; echo "default dev wlan0 scope link" > "$S/route"; echo u-home:home:wlan0 > "$S/active"; echo full > "$S/conn"; run 1440 10
chk "LR-47 a healthy day: no action, no log entry" '[ "$(n "RELOAD|REBOOT|link:|up:|modify")" = 0 ] && [ ! -e "$S/data/wdlog" ]'

echo "$((pass+fail)) checks, $fail failed"
[ $((pass+fail)) -eq 31 ] || { echo "FAIL: expected 31 checks"; exit 1; }
[ "$fail" = 0 ]
