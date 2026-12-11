#!/bin/sh
# uplink_fast_switch — from a Wi-Fi without internet to the LTE dongle in 3 to 5 min (Odoo #2228).
#
# The LIVE ladder on the simulated device of link_repair, minute by minute. New here:
# NetworkManager notices an outage only on its 600 s schedule (or when asked), and the
# path probe answers what the Wi-Fi really does. Times are ladder ticks; the waits
# inside one tick (30 s + probes + connecting, about 1.5 min) come on top.
set -u
. "$(dirname "$0")/../link_repair/device.sh"
stub path-probe 'echo "$(cat "$S/min")" >> "$S/probes"; for i; do
case "$(cat "$S/wifi")" in ok) v=clean; k=3 ;; slow) v=unclean; k=2 ;; *) v=dead; k=0 ;; esac
grep -q "^u-stick:" "$S/active" && { v=clean; k=3; }
printf "{\"iface\":\"%s\",\"verdict\":\"%s\",\"ok\":%s,\"of\":3,\"ms_median\":null,\"reason\":\"stub\"}\n" "$i" "$v" "$k"; done'
stub curl '[ -f "$S/others_ok" ] && printf 200 || printf 000; exit 0'

online() {   # on the home Wi-Fi, dongle in range, NM checks at minutes PHASE, PHASE+10, ...
    new; PHASE=$1; : > "$S/radio_ok"; echo full > "$S/net.u-stick"; echo ok > "$S/wifi"; : > "$S/probes"
    echo 'u-stick|GA-1234|802-11-wireless|yes|-10|50|GA-1234' >> "$S/prof"; echo GA-1234 >> "$S/scan"
    echo "default dev wlan0 scope link" > "$S/route"; echo u-home:home:wlan0 > "$S/active"; echo full > "$S/conn"; echo full > "$S/truth"
}
wifi() { echo "$1" > "$S/wifi"; if [ "$1" = dead ]; then echo limited; else echo full; fi > "$S/internet"; }
go() {   # MINUTES
    _g=$(($1 / 2)); while [ "$_g" -gt 0 ]; do
        if grep -q '^u-stick:' "$S/active"; then echo full; else cat "$S/internet"; fi > "$S/truth"
        [ $(( (m - PHASE) % 10 )) -ne 0 ] || cat "$S/truth" > "$S/conn"
        run 2; _g=$((_g-1)); done
}
switched() { at up:u-stick; }

worst=0; none=0
for phase in 0 2 4 6 8; do      # the outage starts at every point of NM's schedule
    online $phase; go 20; wifi dead; go 12; t=$(switched); [ -n "$t" ] && d=$((t - 20)) || { none=1; d=99; }
    [ "$d" -gt "$worst" ] && worst=$d
done
# 2 min until the first tick sees it (worst case) are added by hand: ticks here start with the outage
chk "FS-01 Wi-Fi without internet: on the dongle 2 min after the first failed check, whenever NM looks (worst: $worst)" '[ "$none" = 0 ] && [ "$worst" = 2 ]'
online 4; go 20; wifi dead; go 2; wifi ok; go 60
chk "FS-02 internet gone for less than 2 min: no switch" '[ -z "$(switched)" ]'
online 4; go 20; i=0; while [ $i -lt 10 ]; do wifi dead; go 2; wifi ok; go 2; i=$((i+1)); done
chk "FS-03 ten short dropouts in 40 min: no switch" '[ -z "$(switched)" ]'
online 4; go 20; i=0; while [ $i -lt 30 ]; do if [ $(( (m * 60) % 300 )) -lt 90 ]; then wifi dead; else wifi ok; fi; go 2; i=$((i+1)); done
chk "FS-12 90 s dropouts every 5 min for an hour: no switch" '[ -z "$(switched)" ]'
online 4; go 20; i=0; while [ $i -lt 20 ]; do wifi dead; go 6; wifi ok; go 6; i=$((i+1)); done; sw=$(n up:u-stick)
chk "FS-13 20 outages of 6 min in 4 h: at most 2 switches to the dongle per hour (was: $sw in 4 h)" '[ "$sw" -ge 1 ] && [ "$sw" -le 8 ]'
online 4; go 20; wifi slow; go 120
chk "FS-04 a slow Wi-Fi that gives answers: no switch" '[ -z "$(switched)" ]'
online 4; : > "$S/others_ok"; go 20; wifi dead; go 120
chk "FS-05 only our own probe host is down (NM then says limited too): nobody switches" '[ -z "$(switched)" ]'
online 4; go 20; wifi slow; echo limited > "$S/internet"; go 20; t=$(switched)
chk "FS-14 a slow Wi-Fi that NM calls limited: only the old, slow way" '[ -n "$t" ] && [ $((t - 20)) -ge 6 ]'
online 4; go 20; echo dead > "$S/wifi"; go 60
chk "FS-06 our probe fails but NetworkManager says full: no switch" '[ -z "$(switched)" ]'
online 4; sed -i '/u-stick/d' "$S/prof"; go 60
chk "FS-07 no dongle and no other way out: no extra probes (only the 10-min report)" '[ "$(wc -l < "$S/probes")" -le 7 ]'
online 4; go 20; wifi dead; go 10; printf 'GA-1234\n' > "$S/scan"; : > "$S/probes"; go 120
chk "FS-08 two hours on the dongle: no extra probes on the SIM (only the 30-min report)" 'grep -q "^u-stick:" "$S/active" && [ "$(wc -l < "$S/probes")" -le 5 ]'
online 4; go 20; : > "$S/route"; : > "$S/active"; rm "$S/radio_ok"; echo none > "$S/conn"; echo none > "$S/internet"; go 6
t=$(at up:); chk "FS-09 Wi-Fi gone completely: the next way is tried after 2 min" '[ -n "$t" ] && [ $((t - 20)) = 2 ]'
online 4; go 20; wifi dead; go 10; wifi ok; go 60
chk "FS-10 the Wi-Fi is back: the device returns to it" 'grep -q "^u-home:" "$S/active"'
online 4; GA_UPLINK_WIFI_FAST=0; export GA_UPLINK_WIFI_FAST; go 20; wifi dead; go 6; s1=$(switched); go 20; s2=$(switched); unset GA_UPLINK_WIFI_FAST
chk "FS-11 switched off: the old, slow way still works" '[ -z "$s1" ] && [ -n "$s2" ]'

echo "$((pass+fail)) checks, $fail failed"; [ $((pass+fail)) -eq 14 ] || { echo "FAIL: expected 14 checks"; exit 1; }; [ "$fail" = 0 ]
