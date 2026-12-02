#!/bin/sh
# customer_wifi - the resident's own Wi-Fi as an uplink rung (Odoo #2227).
#
# The subjects are the REAL scripts: ga-customer-wifi (validation, profile,
# verified join, rollback) and ga-uplink-ladder (the way back from the dongle,
# the switch history). Only the seam to the network is faked: a STATEFUL nmcli
# that behaves like NetworkManager on ONE radio (bringing a profile up drops the
# previous one; a wrong password fails the join; a network with no internet
# joins but does not probe clean). A stub that answers canned strings could not
# show that the previous uplink is really back.
#
# Must-flag AND must-not-flag, both: a validator that refuses a normal SSID with
# a space or an umlaut is switched off by the first resident who owns one.
set -u

ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
OVL="$ROOT/buildroot-external/rootfs-overlay"
HELPER="$OVL/usr/sbin/ga-customer-wifi"
LADDER="$OVL/usr/sbin/ga-uplink-ladder"
PUBLISH="$OVL/usr/libexec/ga-share-publish"
UNITS="$OVL/etc/systemd/system"
WORK="$(mktemp -d -t customer-wifi-XXXXXX)"
trap 'rm -rf "${WORK:?}"' EXIT

pass=0; fail=0
PASS() { echo "  PASS  $1"; pass=$((pass+1)); }
FAIL() { echo "  FAIL  $1 ($2)"; fail=$((fail+1)); }
ok()   { if eval "$2"; then PASS "$1"; else FAIL "$1" "${3:-condition false}"; fi; }

command -v jq >/dev/null 2>&1 || { echo "  SKIP  jq missing on this host"; exit 0; }

# ── the fake NetworkManager: one radio, real consequences ────────────────────
# state under $NM: profiles/<name> (key=value lines), active (the connection on
# wlan0), scan (SSIDs in range), net/<ssid>.psk (the AP's password),
# net/<ssid>.inet (exists = the network has internet)
cat > "$WORK/nmcli" <<'STUB'
#!/bin/sh
{ printf '['; printf '%s][' "$@"; echo ']'; } >> "$NM/argv.log"
esc() { sed 's/\\/\\\\/g; s/:/\\:/g'; }
prof_get() { sed -n "s/^$2=//p" "$NM/profiles/$1" | head -1; }
joinable() {   # profile -> 0 when the AP is in range and the password matches
    _s=$(prof_get "$1" ssid); grep -qxF -- "$_s" "$NM/scan" || return 1
    [ -f "$NM/net/$_s.psk" ] || return 0    # the dongle AP etc: no password check
    [ "$(cat "$NM/net/$_s.psk")" = "$(prof_get "$1" psk)" ]
}
args="$*"
case "$args" in
  *"-t -f NAME,TYPE,AUTOCONNECT connection show") for p in "$NM"/profiles/*; do [ -e "$p" ] || continue; echo "$(basename "$p"):802-11-wireless:$(prof_get "$(basename "$p")" autoconnect)"; done ;;
  *"-t -f NAME,TYPE connection show") for p in "$NM"/profiles/*; do [ -e "$p" ] || continue; echo "$(basename "$p"):802-11-wireless"; done ;;
  *"-t -f NAME connection show") ls "$NM/profiles" ;;
  *"-t -f NAME,DEVICE connection show --active") [ -s "$NM/active" ] && echo "$(cat "$NM/active"):wlan0" ;;
  *"-t -f NAME connection show --active") cat "$NM/active" ;;
  *"-g GENERAL.CONNECTION device show wlan0") cat "$NM/active" ;;
  *"-t -f GENERAL.CONNECTION device show "*) echo "GENERAL.CONNECTION:$(cat "$NM/active")" ;;
  *"-t -f connection.type connection show "*) echo "connection.type:802-11-wireless" ;;
  *"-t -f connection.interface-name connection show "*) echo "connection.interface-name:wlan0" ;;
  *"-g 802-11-wireless.ssid connection show "*) for _a; do :; done; prof_get "$_a" ssid ;;
  *"-t -f 802-11-wireless.ssid connection show "*) for _a; do :; done; echo "802-11-wireless.ssid:$(prof_get "$_a" ssid)" ;;
  *"-t -f SSID device wifi list"*) esc < "$NM/scan" ;;
  *"device wifi rescan"*) : ;;
  *"-t -f CONNECTIVITY general status") echo full ;;
  *"networking connectivity check") echo full ;;
  "connection add type wifi "*)
      shift 4; n=""; : > "$NM/new"
      while [ $# -gt 0 ]; do
        case "$1" in
          con-name) n="$2"; shift 2 ;;
          ssid) echo "ssid=$2" >> "$NM/new"; shift 2 ;;
          connection.autoconnect) echo "autoconnect=$2" >> "$NM/new"; shift 2 ;;
          connection.autoconnect-priority) echo "priority=$2" >> "$NM/new"; shift 2 ;;
          ipv4.route-metric) echo "metric4=$2" >> "$NM/new"; shift 2 ;;
          *) shift 2 ;;
        esac
      done
      [ -n "$n" ] && mv "$NM/new" "$NM/profiles/$n" ;;
  "connection edit "*)
      n="$3"; while IFS= read -r l; do
        case "$l" in "set wifi-sec.psk "*) printf '%s\n' "psk=${l#set wifi-sec.psk }" >> "$NM/profiles/$n"; printf '%s\n' "${l#set wifi-sec.psk }" >> "$NM/stdin.psk" ;; esac
      done ;;
  *"connection up "*)
      for _a; do :; done; n="$_a"
      [ -f "$NM/profiles/$n" ] || exit 10
      : > "$NM/active"                       # one radio: the previous association is gone
      if joinable "$n"; then echo "$n" > "$NM/active"; exit 0; fi
      exit 4 ;;
  "connection modify "*)
      n="$3"; shift 3
      while [ $# -gt 0 ]; do
        case "$1" in
          connection.id) mv "$NM/profiles/$n" "$NM/profiles/$2"; [ "$(cat "$NM/active")" = "$n" ] && echo "$2" > "$NM/active"; n="$2" ;;
          connection.autoconnect) grep -v '^autoconnect=' "$NM/profiles/$n" > "$NM/t"; echo "autoconnect=$2" >> "$NM/t"; mv "$NM/t" "$NM/profiles/$n" ;;
        esac; shift 2
      done ;;
  "connection delete "*)
      n="$3"; [ -f "$NM/profiles/$n" ] || exit 10; rm -f "$NM/profiles/$n"
      [ "$(cat "$NM/active")" = "$n" ] && : > "$NM/active" ;;
  "device connect wlan0")
      for c in openstick-auto GreenAutarky-Install; do [ -f "$NM/profiles/$c" ] && joinable "$c" && { echo "$c" > "$NM/active"; exit 0; }; done; exit 1 ;;
  *) : ;;
esac
exit 0
STUB
cat > "$WORK/probe" <<'STUB'
#!/bin/sh
# per-path probe: clean only when the ACTIVE connection's network has internet
a=$(cat "$NM/active"); s=$(sed -n 's/^ssid=//p' "$NM/profiles/$a" 2>/dev/null | head -1)
if [ -n "$s" ] && [ -f "$NM/net/$s.inet" ]; then v=clean; else v=dead; fi
printf '{"iface":"%s","verdict":"%s","ok":0,"of":1,"ms_median":null,"reason":"stub"}\n' "$1" "$v"
STUB
cat > "$WORK/ip" <<'STUB'
#!/bin/sh
# default routes: wlan0 always; eth0 only when the test says Ethernet is up
d=""; while [ $# -gt 0 ]; do [ "$1" = dev ] && d="$2"; shift; done
case "$d" in
  eth0) [ -f "$NM/eth_default" ] && echo "default dev eth0 scope link" ;;
  *) [ -f "$NM/eth_default" ] && echo "default dev eth0 scope link"; echo "default dev wlan0 scope link" ;;
esac
exit 0
STUB
# The jq on the device image has no Oniguruma (K7, 2026-12-02: "jq was compiled
# without ONIGURUMA regex library"). The helper runs through a jq that aborts
# the way that one does when a program uses a regex function.
cat > "$WORK/jq-noregex" <<'STUB'
#!/bin/sh
for a; do
  case "$a" in *"test("*|*"match("*|*"capture("*|*"sub("*|*"gsub("*|*"scan("*|*"splits("*|*"ascii_downcase"*)
    case "$a" in *"ascii_downcase"*) ;; *) echo "jq: error: jq was compiled without ONIGURUMA regex library. match/test/sub and related functions are not available." >&2; exit 5 ;; esac ;;
  esac
done
exec jq "$@"
STUB
chmod +x "$WORK/nmcli" "$WORK/probe" "$WORK/ip" "$WORK/jq-noregex"

NM="$WORK/nm"; export NM
SENT_SSID='Casa Müller 5G'
SENT_PSK='tr0ub4dor&3-Xyz;$(id)'
OTHER_PSK='definitely-not-it-9'

reset() {   # a device standing on the dongle AP, install Wi-Fi saved, customer Wi-Fi in range
    rm -rf "${NM:?}" "${WORK:?}/dir" "${WORK:?}/hist" "${WORK:?}/run" "${WORK:?}/tried" "${WORK:?}/parked" "${WORK:?}/paths"
    mkdir -p "$NM/profiles" "$NM/net" "$WORK/dir" "$WORK/hist" "$WORK/run" "$WORK/tried"
    printf 'ssid=GA-1234\nautoconnect=yes\npriority=10\n' > "$NM/profiles/openstick-auto"
    printf 'ssid=GreenAutarky-Install\nautoconnect=yes\npriority=-10\n' > "$NM/profiles/GreenAutarky-Install"
    printf 'GA-1234\n%s\nGreenAutarky-Install\n' "$SENT_SSID" > "$NM/scan"
    touch "$NM/net/GA-1234.inet"                       # the dongle has its SIM
    printf '%s' "$SENT_PSK" > "$NM/net/$SENT_SSID.psk"
    touch "$NM/net/$SENT_SSID.inet"
    echo openstick-auto > "$NM/active"
}
helper_env() {
    GA_JQ="$WORK/jq-noregex" GA_NMCLI="$WORK/nmcli" GA_CWIFI_DIR="$WORK/dir" GA_UPLINK_LADDER="$LADDER" GA_UPLINK_PATH_PROBE="$WORK/probe" \
    GA_LADDER_TRIED_DIR="$WORK/tried" GA_CWIFI_STATE_DIR="$WORK/run" GA_WIFI_LOCK="$WORK/lock" GA_LADDER_SYS_NET="$WORK/sys" \
    GA_UPLINK_HIST_DIR="$WORK/hist" GA_LADDER_STATE="$WORK/state" GA_CWIFI_UP_TIMEOUT_S=1 GA_IP="$WORK/ip" \
    GA_LADDER_NOW=1000000 env "$@"
}
mkdir -p "$WORK/sys/eth0"; printf '0\n' > "$WORK/sys/eth0/carrier"
req() {   # req <op> <ssid> <psk>  -> writes the request file the way Core does
    jq -n --arg op "$1" --arg ssid "$2" --arg psk "$3" '{v:1,op:$op,id:"req-0001-test",ssid:$ssid,psk:$psk}' > "$WORK/dir/customer-wifi-request.json"
}
apply() { helper_env sh "$HELPER" apply >"$WORK/apply.out" 2>&1; }
res() { jq -r ".$1" "$WORK/dir/customer-wifi-result.json" 2>/dev/null; }
nswitch() { if [ -s "$WORK/hist/switches" ]; then wc -l < "$WORK/hist/switches" | tr -d ' '; else echo 0; fi; }

echo ""
echo "=== customer Wi-Fi (Odoo #2227) ==="

# ── 1. validation: must-flag and must-not-flag ──────────────────────────────
echo "--- validation ---"
v() { jq -n --arg ssid "$2" --arg psk "$3" '{v:1,op:"set",id:"abcdefgh12",ssid:$ssid,psk:$psk}' | GA_JQ="$WORK/jq-noregex" sh "$HELPER" validate; [ $? -eq "$1" ]; }
LONG63=$(printf 'a%.0s' $(seq 63)); HEX64=$(printf 'ab%.0s' $(seq 32)); NOHEX64=$(printf 'g%.0s' $(seq 64))
S32=$(printf 'x%.0s' $(seq 32)); S33=$(printf 'x%.0s' $(seq 33))
ok "a normal SSID with a space and an umlaut is accepted" 'v 0 "$SENT_SSID" "correct horse battery"'
ok "a 63-character passphrase is accepted"  'v 0 x "$LONG63"'
ok "a 64-hex raw key is accepted"           'v 0 x "$HEX64"'
ok "shell metacharacters in SSID and PSK are DATA and accepted" 'v 0 "a\$(id);\`x\`\"b" "p\$(id)\`id\`;&| x1"'
ok "a 32-byte SSID is accepted"             'v 0 "$S32" "correct horse"'
ok "a 33-byte SSID is refused"              'v 1 "$S33" "correct horse"'
ok "an empty SSID is refused"               'v 1 "" "correct horse"'
ok "an SSID with a newline is refused (a second nmcli editor command)" 'v 1 "$(printf "a\nquit")" "correct horse"'
ok "an SSID with a control character is refused" 'v 1 "$(printf "a\001b")" "correct horse"'
ok "a 7-character passphrase is refused"    'v 1 x 1234567'
ok "a 64-character non-hex key is refused"  'v 1 x "$NOHEX64"'
ok "a passphrase with a leading space is refused" 'v 1 x " correct horse"'
ok "a passphrase with a newline is refused (it would inject a second editor command)" 'v 1 x "$(printf "correct\nquit horse")"'
ok "a non-ASCII passphrase is refused (WPA2 passphrases are ASCII)" 'v 1 x "correct horsé"'
ok "an unknown op is refused" 'jq -n "{v:1,op:\"rm\",id:\"abcdefgh12\"}" | GA_JQ="$WORK/jq-noregex" sh "$HELPER" validate; [ $? -eq 1 ]'
ok "a request id with shell characters is refused" 'jq -n "{v:1,op:\"forget\",id:\"a;b;c;d;e;f\"}" | GA_JQ="$WORK/jq-noregex" sh "$HELPER" validate; [ $? -eq 1 ]'
ok "a forget request needs no SSID/PSK" 'jq -n "{v:1,op:\"forget\",id:\"abcdefgh12\"}" | GA_JQ="$WORK/jq-noregex" sh "$HELPER" validate'

# ── 2. the profile: priority below eth, above the dongle ────────────────────
echo "--- a good password: the profile and the switch ---"
reset; req set "$SENT_SSID" "$SENT_PSK"; apply
P="$NM/profiles/ga-customer-wifi"
ok "result is connected" '[ "$(res state)" = connected ]' "state=$(res state) out=$(cat "$WORK/apply.out")"
ok "the request file is gone (the password does not linger)" '[ ! -e "$WORK/dir/customer-wifi-request.json" ]'
ok "profile exists under its fixed name" '[ -f "$P" ]'
ok "autoconnect-priority 15: above the dongle AP (10) and the install Wi-Fi (-10)" 'grep -qx "priority=15" "$P"'
ok "route metric 300: below Ethernet (100), above the dongle AP (500)" 'grep -qx "metric4=300" "$P"'
ok "autoconnect is on once the join is verified" 'grep -qx "autoconnect=yes" "$P"'
ok "the radio carries the customer Wi-Fi" '[ "$(cat "$NM/active")" = ga-customer-wifi ]'
ok "the temporary profile is gone" '[ ! -f "$NM/profiles/ga-customer-wifi.new" ]'
ok "the dongle AP profile still exists, unchanged" '[ -f "$NM/profiles/openstick-auto" ] && grep -qx "priority=10" "$NM/profiles/openstick-auto" && grep -qx "autoconnect=yes" "$NM/profiles/openstick-auto"'
ok "nothing ever modified or deleted the dongle profile" '! grep -E "(modify|delete)\]\[openstick-auto" "$NM/argv.log"'
ok "one switch recorded: dongle -> customer Wi-Fi" '[ "$(nswitch)" = 1 ] && jq -e ".from==\"openstick-auto\" and .to==\"ga-customer-wifi\" and .seq==1" "$WORK/hist/switches" >/dev/null'
ok "the password reached nmcli over stdin" 'grep -qxF -- "$SENT_PSK" "$NM/stdin.psk"'
ok "the password is NOT in any nmcli argv" '! grep -qF -- "tr0ub4dor" "$NM/argv.log"'
ok "the SSID arrived as ONE argv word, byte for byte" 'grep -qF -- "[ssid][$SENT_SSID]" "$NM/argv.log"'

# ── 3. wrong password: falls back, never offline ────────────────────────────
echo "--- a wrong password falls back ---"
reset; req set "$SENT_SSID" "$OTHER_PSK"; apply
ok "result is join_failed" '[ "$(res state)" = join_failed ]' "state=$(res state)"
ok "the previous uplink (dongle) is back on the radio" '[ "$(cat "$NM/active")" = openstick-auto ]'
ok "the wrong-password profile is not kept" '[ ! -f "$P" ] && [ ! -f "$NM/profiles/ga-customer-wifi.new" ]'
ok "the dongle profile was not touched" '! grep -E "(modify|delete)\]\[openstick-auto" "$NM/argv.log"'
ok "no switch recorded (the net result is no switch)" '[ "$(nswitch)" = 0 ]'
reset; echo GreenAutarky-Install > "$NM/active"; touch "$NM/net/GreenAutarky-Install.inet"; req set "$SENT_SSID" "$OTHER_PSK"; apply
ok "previous = install Wi-Fi: it is back" '[ "$(cat "$NM/active")" = GreenAutarky-Install ] && [ "$(res state)" = join_failed ]'

# ── 4. no internet: falls back, profile kept ────────────────────────────────
echo "--- a Wi-Fi without internet falls back ---"
reset; rm -f "$NM/net/$SENT_SSID.inet"; req set "$SENT_SSID" "$SENT_PSK"; apply
ok "result is no_internet" '[ "$(res state)" = no_internet ]' "state=$(res state)"
ok "the dongle carries the device again" '[ "$(cat "$NM/active")" = openstick-auto ]'
ok "the profile is kept (the router may come back), autoconnect on" '[ -f "$P" ] && grep -qx "autoconnect=yes" "$P"'
ok "both legs are in the switch history, in order" '[ "$(nswitch)" = 2 ] && jq -s -e ".[0].to==\"ga-customer-wifi\" and .[1].from==\"ga-customer-wifi\" and .[1].to==\"openstick-auto\" and (.[1].seq > .[0].seq)" "$WORK/hist/switches" >/dev/null'
ok "the ladder is told to wait before trying again (bar set)" '[ -s "$WORK/tried/ga-customer-wifi" ]'

# ── 5. not found / invalid: nothing changes ─────────────────────────────────
echo "--- out of range and invalid change nothing ---"
reset; req set "Not Here" "$SENT_PSK"; apply
ok "an SSID that is not in range: not_found, radio untouched" '[ "$(res state)" = not_found ] && [ "$(cat "$NM/active")" = openstick-auto ] && ! grep -q "\[connection\]\[add\]" "$NM/argv.log" && ! grep -q "\]\[up\]\[" "$NM/argv.log"'
reset; printf '{"v":1,"op":"set","id":"req-0001-test","ssid":"x","psk":"short"}' > "$WORK/dir/customer-wifi-request.json"; apply
ok "an invalid request: invalid, no profile, radio untouched" '[ "$(res state)" = invalid ] && [ ! -f "$P" ] && [ "$(cat "$NM/active")" = openstick-auto ]'
reset; printf 'not json at all' > "$WORK/dir/customer-wifi-request.json"; apply
ok "garbage in the request file: invalid, request deleted" '[ "$(res state)" = invalid ] && [ ! -e "$WORK/dir/customer-wifi-request.json" ]'

# ── 6. injection: the SSID is data, never code ──────────────────────────────
echo "--- no shell injection into nmcli ---"
reset; INJ='a$(touch P1);`touch P2`'; INJP='p$(touch P3)`touch P4`;&|x1234'
printf '%s\n' "$INJ" >> "$NM/scan"
req set "$INJ" "$INJP"; (cd "$WORK" && apply)
ok "no injected command ran" '[ ! -e "$WORK/P1" ] && [ ! -e "$WORK/P2" ] && [ ! -e "$WORK/P3" ] && [ ! -e "$WORK/P4" ]'
ok "the hostile SSID reached nmcli as one literal word" 'grep -qF -- "[ssid][$INJ]" "$NM/argv.log"'

# ── 7. credentials never leave the device ───────────────────────────────────
echo "--- credentials stay on the device ---"
reset; req set "$SENT_SSID" "$SENT_PSK"; apply
run_ladder() {
    helper_env GA_BOARD_CONF="$WORK/none" GA_LADDER_BOOT_MARK="$WORK/booted" \
        GA_LADDER_PARK_DIR="$WORK/parked" GA_LADDER_STATUS="$WORK/ga-uplink.json" GA_SHARE_PUBLISH="$PUBLISH" \
        GA_SHARE_STAGE_DIR="$WORK/stage" GA_UPLINK_PATHS_DIR="$WORK/paths" GA_LADDER_RESCAN_WAIT_S=0 \
        GA_UPLINK_STRIKE_GAP_S=0 GA_LADDER_NOW="${1:-1000000}" sh "$LADDER" >"$WORK/ladder.out" 2>&1
}
run_ladder
ok "ga-uplink.json was published" '[ -s "$WORK/ga-uplink.json" ] && jq -e . "$WORK/ga-uplink.json" >/dev/null' "$(cat "$WORK/ladder.out" | head -3)"
ok "ga-uplink.json carries the customer_wifi object" 'jq -e ".customer_wifi.configured==true and .customer_wifi.active==true" "$WORK/ga-uplink.json" >/dev/null' "$(jq -c .customer_wifi "$WORK/ga-uplink.json" 2>/dev/null)"
leak=""
for f in "$WORK/ga-uplink.json" "$WORK/hist/switches" "$WORK/dir/customer-wifi-result.json" "$WORK/ladder.out" "$WORK/apply.out"; do
    grep -qF -- 'Müller' "$f" 2>/dev/null && leak="$leak ssid:$(basename "$f")"
    grep -qF -- 'tr0ub4dor' "$f" 2>/dev/null && leak="$leak psk:$(basename "$f")"
done
ok "neither SSID nor password is in ga-uplink.json, the switch history, the result file or any log" '[ -z "$leak" ]' "found in:$leak"
ok "the fm-bound artefacts only know the fixed profile name" 'grep -q "ga-customer-wifi" "$WORK/ga-uplink.json"'
ok "the helper has no network client at all (no curl/wget/mqtt/fleet-manager)" '! grep -vE "^[[:space:]]*#" "$HELPER" | grep -qE "curl|wget|mosquitto|fleet"'

# ── 8. the ladder: the way back from the dongle ─────────────────────────────
echo "--- ladder: back from the dongle to the customer Wi-Fi ---"
back_setup() {   # customer profile saved, device standing on the dongle
    reset; req set "$SENT_SSID" "$SENT_PSK"; apply
    echo openstick-auto > "$NM/active"; rm -rf "${WORK:?}/hist" "${WORK:?}/tried" "${WORK:?}/run" "${WORK:?}/paths" "${WORK:?}/parked" "${WORK:?}/state"*
    mkdir -p "$WORK/hist" "$WORK/tried" "$WORK/run"; : > "$NM/argv.log"
}
back_setup; run_ladder 2000000
ok "customer Wi-Fi in range and clean: the ladder moves back" '[ "$(cat "$NM/active")" = ga-customer-wifi ]'
ok "recorded as ONE switch with a reason" '[ "$(nswitch)" = 1 ] && jq -e ".from==\"openstick-auto\" and .to==\"ga-customer-wifi\" and (.reason|test(\"back in range\"))" "$WORK/hist/switches" >/dev/null'
ok "the dongle profile is untouched by the move" '! grep -E "(modify|delete)\]\[openstick-auto" "$NM/argv.log"'
: > "$NM/argv.log"; run_ladder 2000060
ok "standing on the customer Wi-Fi already: no further switching" '! grep -q "\[connection\]\[up\]" "$NM/argv.log" && [ "$(nswitch)" = 1 ]'

back_setup; rm -f "$NM/net/$SENT_SSID.inet"; run_ladder 2000000
ok "customer Wi-Fi joins but has no internet: the dongle is restored in the SAME tick" '[ "$(cat "$NM/active")" = openstick-auto ]'
ok "both legs recorded (there and back), seq increasing" '[ "$(nswitch)" = 2 ] && jq -s -e ".[1].seq == (.[0].seq + 1) and .[1].to==\"openstick-auto\" and (.[1].reason|test(\"fell back\"))" "$WORK/hist/switches" >/dev/null'
: > "$NM/argv.log"; run_ladder 2000120
ok "back-off: two minutes later it does NOT try the customer Wi-Fi again" '! grep -q "\]\[up\]\[ga-customer-wifi" "$NM/argv.log"'
: > "$NM/argv.log"; run_ladder 2000700
ok "after the back-off it tries again (a growing wait, not a ban)" 'grep -q "\]\[up\]\[ga-customer-wifi" "$NM/argv.log"'
ok "...and the failure counter grew" '[ "$(jq -r .customer_wifi.fails "$WORK/ga-uplink.json")" -ge 2 ]' "$(jq -c .customer_wifi "$WORK/ga-uplink.json")"

back_setup; printf '%s' "$OTHER_PSK" > "$NM/net/$SENT_SSID.psk"; run_ladder 2000000
ok "password changed at the router (join fails): dongle restored" '[ "$(cat "$NM/active")" = openstick-auto ]'
ok "failure counted and the profile barred for a while" '[ "$(cat "$WORK/run/fails")" = 1 ] && [ -s "$WORK/tried/ga-customer-wifi" ]'

back_setup; sed -i "/^$SENT_SSID\$/d" "$NM/scan"; run_ladder 2000000
ok "customer Wi-Fi out of range: no attempt, dongle undisturbed" '[ "$(cat "$NM/active")" = openstick-auto ] && ! grep -q "\[connection\]\[up\]" "$NM/argv.log"'
back_setup; rm -f "$NM/profiles/ga-customer-wifi"; run_ladder 2000000
ok "no customer Wi-Fi saved: the ladder behaves as before (no attempt)" '[ "$(cat "$NM/active")" = openstick-auto ] && ! grep -q "\[connection\]\[up\]" "$NM/argv.log" && jq -e ".customer_wifi.configured==false" "$WORK/ga-uplink.json" >/dev/null'
back_setup; GA_UPLINK_CWIFI=0 run_ladder 2000000
ok "kill switch GA_UPLINK_CWIFI=0 leaves the radio alone" '[ "$(cat "$NM/active")" = openstick-auto ]'
back_setup; mkdir -p "$WORK/parked"; echo 9999999 > "$WORK/parked/ga-customer-wifi"; run_ladder 2000000
ok "a profile the ladder parked is not tried back" '[ "$(cat "$NM/active")" = openstick-auto ] && ! grep -q "\[connection\]\[up\]" "$NM/argv.log"'

# ── 9. forget ───────────────────────────────────────────────────────────────
echo "--- forget ---"
reset; req set "$SENT_SSID" "$SENT_PSK"; apply; echo openstick-auto > "$NM/active"
req forget "" ""; apply
ok "forget removes the profile; the dongle stays" '[ "$(res state)" = forgotten ] && [ ! -f "$P" ] && [ -f "$NM/profiles/openstick-auto" ]'
reset; req set "$SENT_SSID" "$SENT_PSK"; apply; rm -f "$NM/profiles/openstick-auto" "$NM/profiles/GreenAutarky-Install"; printf '%s\n' "$SENT_SSID" > "$NM/scan"
req forget "" ""; apply
ok "forget while the customer Wi-Fi is the ONLY way out: refused, profile kept" '[ "$(res state)" = refused_last_uplink ] && [ -f "$P" ] && [ "$(cat "$NM/active")" = ga-customer-wifi ]'
reset; req set "$SENT_SSID" "$SENT_PSK"; apply; rm -f "$NM/profiles/openstick-auto" "$NM/profiles/GreenAutarky-Install"; printf '%s\n' "$SENT_SSID" > "$NM/scan"
printf '1\n' > "$WORK/sys/eth0/carrier"; : > "$NM/eth_default"
req forget "" ""; apply
ok "forget with Ethernet carrying the device: allowed" '[ "$(res state)" = forgotten ] && [ ! -f "$P" ]'
printf '0\n' > "$WORK/sys/eth0/carrier"; rm -f "$NM/eth_default"

# ── 10. wiring ──────────────────────────────────────────────────────────────
echo "--- wiring ---"
ok "the .path unit watches the request file Core writes" 'grep -q "^PathChanged=.*/greenautarky_secrets/customer-wifi-request.json" "$UNITS/ga-customer-wifi.path"'
ok "the .path unit is enabled (paths.target.wants)" '[ -L "$UNITS/paths.target.wants/ga-customer-wifi.path" ]'
ok "the service runs the helper with apply" 'grep -q "^ExecStart=/usr/sbin/ga-customer-wifi apply" "$UNITS/ga-customer-wifi.service"'
ok "the service is not RemainAfterExit (a .path cannot re-trigger an active unit)" '! grep -q "^RemainAfterExit" "$UNITS/ga-customer-wifi.service"'
ok "the helper is executable" '[ -x "$HELPER" ]'
ok "the request dir is Core's private config dir, not the /share bridge" '! grep -q "/share" "$UNITS/ga-customer-wifi.path" && grep -q "supervisor/homeassistant/.storage/greenautarky_secrets" "$UNITS/ga-customer-wifi.path"'

echo ""
echo "Results: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
