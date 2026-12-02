#!/bin/sh
# customer_wifi_device - the resident's own Wi-Fi ON the device (Odoo #2227).
#
# The decisions (validation, rollback, back-off, no credential in any fm-bound
# artefact) are proven host-side in tests/ga_tests/customer_wifi against a
# stateful fake NetworkManager. What only a device answers: is the helper
# installed, does the REAL path unit fire on the request file Core writes, does
# the REAL nmcli accept the profile (priority/metric as asserted), does a join
# that fails really leave the device on its previous uplink, and is nothing of
# the credentials in what the fleet-manager reads.
#
#   CWD-01..02  helper installed; the .path unit is enabled and active
#   CWD-03      an invalid request changes nothing and is answered
#   CWD-04      an SSID that is not in range: not_found, radio untouched
#   CWD-05      a hostile SSID is data: no injected command ran
#   CWD-06      WRONG PASSWORD on an in-range SSID: join_failed, previous uplink
#               back, device online (opt-in: GA_CWD_WRONG_PSK_SSID=<in-range SSID>;
#               it MOVES THE RADIO, so also GA_TEST_DESTRUCTIVE=1)
#   CWD-07      a REAL test AP: connected, priority 15, metric 300, a switch is
#               logged, forget returns to the previous uplink
#               (opt-in: GA_CWD_TEST_SSID + GA_CWD_TEST_PSK; SKIP without a test AP)
#   CWD-08      the SSIDs sent in this run are in no fm-bound artefact
#   CWD-09      the dongle AP profile is byte-for-byte as before (priority, metric,
#               autoconnect) after everything above
#   CWD-10      ga-uplink.json carries "customer_wifi" (images whose ladder has it)
#
# Passwords are never printed: they are read from the environment and passed to
# the request file only.
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/../lib/test_helpers.sh"

suite_start "Customer Wi-Fi on the device (Odoo #2227)"

HELPER="${GA_CWD_HELPER:-/usr/sbin/ga-customer-wifi}"
LADDER="${GA_CWD_LADDER:-/usr/sbin/ga-uplink-ladder}"
DIR="${GA_CWD_DIR:-/mnt/data/supervisor/homeassistant/.storage/greenautarky_secrets}"
REQ="$DIR/customer-wifi-request.json"
RESULT="$DIR/customer-wifi-result.json"
STATUS="${GA_UPLD_STATUS:-/mnt/data/supervisor/share/ga-uplink.json}"
PROFILE=ga-customer-wifi
DONGLE="${GA_CWD_DONGLE_PROFILE:-openstick-auto}"
WAIT_S="${GA_CWD_WAIT_S:-180}"
SENT_FILE=$(mktemp)
trap 'rm -f "$SENT_FILE"' EXIT

if [ ! -x "$HELPER" ]; then
  for _i in CWD-01 CWD-02 CWD-03 CWD-04 CWD-05 CWD-06 CWD-07 CWD-08 CWD-09 CWD-10; do
    skip_test "$_i" "customer Wi-Fi" "no $HELPER - this image predates Odoo #2227"
  done
  suite_end; exit 0
fi

run_test "CWD-01" "ga-customer-wifi is installed and executable" "test -x '$HELPER'"
if systemctl is-enabled ga-customer-wifi.path >/dev/null 2>&1; then
  PATH_UNIT=1
  show_verdict "CWD-02" "ga-customer-wifi.path is enabled and ACTIVE" \
    "$([ "$(systemctl is-active ga-customer-wifi.path 2>/dev/null)" = active ] && echo 0 || echo 1)" "$(systemctl is-active ga-customer-wifi.path 2>&1)"
else
  PATH_UNIT=0
  skip_test "CWD-02" "the .path unit fires the helper" "no ga-customer-wifi.path on this host (a hand-deployed helper): requests are applied by running '$HELPER apply' directly"
fi

active_conn() { nmcli -g GENERAL.CONNECTION device show wlan0 2>/dev/null | head -1; }
dongle_snapshot() {
  nmcli -g connection.autoconnect,connection.autoconnect-priority,ipv4.route-metric connection show "$DONGLE" 2>/dev/null | tr '\n' '|'
}
DONGLE_BEFORE=""
nmcli -t -f NAME connection show 2>/dev/null | grep -qxF "$DONGLE" && DONGLE_BEFORE=$(dongle_snapshot)

# send <json>: hand the request over the way HA Core does, wait for the answer.
send() {
  rm -f "$RESULT"
  _t="$DIR/.req.$$"
  ( umask 077; printf '%s' "$1" > "$_t" ) && mv -f "$_t" "$REQ"
  if [ "$PATH_UNIT" = 0 ]; then "$HELPER" apply >/dev/null 2>&1; fi
  _w=0
  while [ ! -s "$RESULT" ] && [ "$_w" -lt "$WAIT_S" ]; do sleep 2; _w=$((_w + 2)); done
  jq -r '.state // "none"' "$RESULT" 2>/dev/null || echo none
}
mkreq() {   # mkreq <op> <ssid> <psk>
  jq -nc --arg op "$1" --arg ssid "$2" --arg psk "$3" --arg id "cwd-$(date +%s)-$$" '{v:1,op:$op,id:$id,ssid:$ssid,psk:$psk}'
}
mkdir -p "$DIR" 2>/dev/null

# CWD-03: invalid -> answered, nothing changed
A0=$(active_conn)
S=$(send '{"v":1,"op":"set","id":"cwd-invalid-0001","ssid":"x","psk":"short"}')
run_test "CWD-03" "an invalid request is answered 'invalid', consumed, and changes nothing" \
  "[ '$S' = invalid ] && [ ! -e '$REQ' ] && [ \"\$(active_conn)\" = '$A0' ] && ! nmcli -t -f NAME connection show | grep -qxF '$PROFILE.new'"

# CWD-04: out of range
GHOST="ga-test-not-in-range-$$"
printf '%s\n' "$GHOST" >> "$SENT_FILE"
S=$(send "$(mkreq set "$GHOST" 'correct horse battery')")
run_test "CWD-04" "an SSID that is not in range: 'not_found', the radio is not touched, no profile left" \
  "[ '$S' = not_found ] && [ \"\$(active_conn)\" = '$A0' ] && ! nmcli -t -f NAME connection show | grep -qxF '$PROFILE'"

# CWD-05: hostile SSID
EVIL='a$(touch /tmp/c1)`touch c2`'
rm -f /tmp/c1 /tmp/c2 /tmp/c3 ./c2
S=$(send "$(mkreq set "$EVIL" 'p$(touch /tmp/c3)`x`;&|abcd')")
run_test "CWD-05" "a hostile SSID/password is data: answered not_found, no injected command ran" \
  "[ '$S' = not_found ] && [ ! -e /tmp/c1 ] && [ ! -e /tmp/c2 ] && [ ! -e ./c2 ] && [ ! -e /tmp/c3 ]"
printf '%s\n' "$EVIL" >> "$SENT_FILE"

# CWD-06: wrong password on a real in-range network
if [ -z "${GA_CWD_WRONG_PSK_SSID:-}" ]; then
  skip_test "CWD-06" "wrong password falls back" "set GA_CWD_WRONG_PSK_SSID=<an SSID in range> (it moves the radio)"
elif ga_destructive "CWD-06" "wrong password falls back to the previous uplink"; then
  printf '%s\n' "$GA_CWD_WRONG_PSK_SSID" >> "$SENT_FILE"
  A1=$(active_conn)
  S=$(send "$(mkreq set "$GA_CWD_WRONG_PSK_SSID" "wrong-password-$$-zz")")
  # the previous uplink must be back, on the radio, with a default route and a clean probe
  _ok=1; _w=0
  while [ "$_w" -lt 60 ]; do
    [ "$(active_conn)" = "$A1" ] && ip -4 route show default dev wlan0 | grep -q . && { _ok=0; break; }
    sleep 3; _w=$((_w + 3))
  done
  show_verdict "CWD-06" "wrong password: 'join_failed', previous uplink back on the radio with a default route" \
    "$([ "$S" = join_failed ] && echo "$_ok" || echo 1)" "state=$S active_before='$A1' active_now='$(active_conn)'"
  run_test "CWD-06b" "...the profile of the wrong password is NOT kept" \
    "! nmcli -t -f NAME connection show | grep -qxF '$PROFILE' && ! nmcli -t -f NAME connection show | grep -qxF '$PROFILE.new'"
  run_test "CWD-06c" "...and the device is online again (NM's own probe)" \
    "[ \"\$(nmcli networking connectivity check 2>/dev/null | head -1)\" = full ]"
fi

# CWD-07: a real AP
if [ -z "${GA_CWD_TEST_SSID:-}" ] || [ -z "${GA_CWD_TEST_PSK:-}" ]; then
  skip_test "CWD-07" "connect to a real test AP: profile priority/metric, switch logged, forget" "no test AP (GA_CWD_TEST_SSID / GA_CWD_TEST_PSK unset)"
elif ga_destructive "CWD-07" "connect to a real test AP"; then
  printf '%s\n' "$GA_CWD_TEST_SSID" >> "$SENT_FILE"
  A2=$(active_conn)
  S=$(send "$(mkreq set "$GA_CWD_TEST_SSID" "$GA_CWD_TEST_PSK")")
  show_verdict "CWD-07a" "a real AP: 'connected'" "$([ "$S" = connected ] && echo 0 || echo 1)" "state=$S"
  PR=$(nmcli -g connection.autoconnect-priority,ipv4.route-metric,connection.autoconnect connection show "$PROFILE" 2>/dev/null | tr '\n' ' ')
  show_verdict "CWD-07b" "profile: autoconnect-priority 15, route metric 300, autoconnect yes" \
    "$([ "$PR" = "15 300 yes " ] && echo 0 || echo 1)" "$PR"
  show_verdict "CWD-07c" "the switch is in ga-uplink.json switches (reason + seq)" \
    "$(jq -e '[.switches[]? | select(.to=="'"$PROFILE"'")] | length >= 1' "$STATUS" >/dev/null 2>&1 && echo 0 || echo 1)" "$(jq -c '.switches[-1:]' "$STATUS" 2>/dev/null)"
  S=$(send "$(jq -nc --arg id "cwd-forget-$$" '{v:1,op:"forget",id:$id}')")
  show_verdict "CWD-07d" "forget: removed, the device is back on a working uplink" \
    "$([ "$S" = forgotten ] && ! nmcli -t -f NAME connection show | grep -qxF "$PROFILE" && ip -4 route show default | grep -q . && echo 0 || echo 1)" "state=$S active='$(active_conn)' (was '$A2')"
fi

# CWD-08: no sent SSID in anything the fm reads
LEAK=""
for f in "$STATUS" "$RESULT"; do
  [ -r "$f" ] || continue
  while IFS= read -r s; do [ -n "$s" ] && grep -qF -- "$s" "$f" && LEAK="$LEAK $(basename "$f")"; done < "$SENT_FILE"
done
JL=$(journalctl -t ga-customer-wifi -t ga-uplink-ladder --since "-30min" --no-pager -q 2>/dev/null)
while IFS= read -r s; do [ -n "$s" ] && printf '%s' "$JL" | grep -qF -- "$s" && LEAK="$LEAK journal"; done < "$SENT_FILE"
show_verdict "CWD-08" "none of the SSIDs sent in this run is in ga-uplink.json, the result file or the journal" \
  "$([ -z "$LEAK" ] && echo 0 || echo 1)" "found in:${LEAK:- nowhere}"

# CWD-09: the dongle profile is as before
if [ -z "$DONGLE_BEFORE" ]; then
  skip_test "CWD-09" "dongle AP profile untouched" "no '$DONGLE' profile on this device (no dongle was ever joined)"
else
  show_verdict "CWD-09" "dongle AP profile '$DONGLE': autoconnect/priority/metric unchanged" \
    "$([ "$(dongle_snapshot)" = "$DONGLE_BEFORE" ] && echo 0 || echo 1)" "before=$DONGLE_BEFORE now=$(dongle_snapshot)"
fi

# CWD-10: the status schema (only where the installed ladder knows the field)
if grep -q customer_wifi "$LADDER" 2>/dev/null; then
  run_test_ready "CWD-10a" "ga-uplink.json exists" "test -s '$STATUS'" "${GA_DEVT_WAIT_S:-240}" "test -s '$STATUS'"
  show_verdict "CWD-10" "ga-uplink.json carries customer_wifi {configured, active, fails, barred_until} (no ssid key)" \
    "$(jq -e '.customer_wifi | (.configured|type=="boolean") and (.active|type=="boolean" or .active==null) and (has("ssid")|not) and (has("psk")|not)' "$STATUS" >/dev/null 2>&1 && echo 0 || echo 1)" "$(jq -c '.customer_wifi' "$STATUS" 2>/dev/null)"
else
  skip_test "CWD-10" "ga-uplink.json carries customer_wifi" "the installed ladder predates #2227"
fi

suite_end
