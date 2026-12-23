#!/bin/sh
# Withdrawing the Ethernet consent (Odoo #2226): the guard, driven for real.
#
# Subject under test: the REAL ga-manage-ethernet (`withdraw`, `uplink-check`)
# and the REAL ga-ethernet-request handler. Stubbed are only the seams to the
# machine: nmcli, ip, sleep, logger and the per-interface path probe (it is its
# own helper with its own suite, tests/ga_tests/uplink_path_probe).
#
# Both polarities on purpose: a guard that refuses everything would be switched
# off by the first resident it locks in, so half of the cases must be ALLOWED.
#   no LTE declared            -> refused, nothing touched
#   LTE expected, alt clean    -> allowed, Ethernet down
# plus: no alternative / alternative not clean / override / already off /
# hostile ga-network.conf / the alternative dying when Ethernet goes down
# (rolled back) / the request file as an untrusted input.
set -u

ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
OVL="$ROOT/buildroot-external/rootfs-overlay"
MANAGE="${GA_ETHW_MANAGE:-$OVL/usr/sbin/ga-manage-ethernet}"
REQH="${GA_ETHW_REQUEST:-$OVL/usr/libexec/ga-ethernet-request}"
export GA_SHARE_READ="${GA_SHARE_READ:-$OVL/usr/libexec/ga-share-read}"   # the reader the scripts under test call
WORK="$(mktemp -d -t eth-withdraw-XXXXXX)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/bin" "$WORK/share" "$WORK/cfg" "$WORK/stage"

pass=0; fail=0
PASS() { echo "  PASS  $1"; pass=$((pass+1)); }
FAIL() { echo "  FAIL  $1 ($2)"; fail=$((fail+1)); }
need() { command -v "$1" >/dev/null 2>&1 || { echo "FAIL: $1 is required to run this suite"; exit 1; }; }
need jq

cat > "$WORK/bin/nmcli" <<'STUB'
#!/bin/sh
echo "nmcli $*" >> "$ACT_LOG"
case "$*" in
  *"-f DEVICE,TYPE,STATE device status") cat "$NM_DEVICES" ;;
  *"-f NAME,DEVICE connection show")      echo "Wired connection 1:eth0" ;;
  *) : ;;
esac
STUB
cat > "$WORK/bin/ip" <<'STUB'
#!/bin/sh
echo "ip $*" >> "$ACT_LOG"
exit 0
STUB
printf '#!/bin/sh\nexit 0\n' > "$WORK/bin/sleep"
printf '#!/bin/sh\nexit 0\n' > "$WORK/bin/logger"
# probe: verdict per interface from $PROBE_DIR/<iface>; flips to $PROBE_DIR/<iface>.after
# once Ethernet has been taken down (the "alternative dies with it" case)
cat > "$WORK/bin/probe" <<'STUB'
#!/bin/sh
for i; do
  v=$(cat "$PROBE_DIR/$i" 2>/dev/null || echo dead)
  if grep -q "^ip link set eth0 down" "$ACT_LOG" 2>/dev/null && [ -f "$PROBE_DIR/$i.after" ]; then v=$(cat "$PROBE_DIR/$i.after"); fi
  printf '{"iface":"%s","verdict":"%s","ok":0,"of":2,"ms_median":null,"reason":"stub"}\n' "$i" "$v"
done
STUB
printf '#!/bin/sh\ncat > "$1"\n' > "$WORK/bin/publish"
chmod +x "$WORK/bin/"*

reset() {
  : > "$WORK/act.log"; rm -rf "$WORK/probe" "$WORK/share/"* "$WORK/cfg/"* "$WORK/stage/"* "$WORK/force"
  mkdir -p "$WORK/probe"
  printf 'GA_ETHERNET_ENABLED=true\n' > "$WORK/ga-env.conf"
  printf 'eth0:ethernet:connected\nwlan0:wifi:connected\nlo:loopback:connected (externally)\nwt0:wireguard:connected (externally)\n' > "$WORK/devices"
  echo clean > "$WORK/probe/wlan0"
}
m() {   # m <verb>  -> stdout of ga-manage-ethernet, exit in $RC
  OUT=$(PATH="$WORK/bin:$PATH" ACT_LOG="$WORK/act.log" NM_DEVICES="$WORK/devices" PROBE_DIR="$WORK/probe" \
    GA_ENV_FILE="$WORK/ga-env.conf" GA_SHARE_DIR="$WORK/share" GA_SHARE_PUBLISH="$WORK/bin/publish" \
    GA_FORCE_BOOT="$WORK/force" GA_GM_DATA_DIR="$WORK/gm" GA_BOARD_CONF=/nonexistent GA_LABEL_FILE=/nonexistent \
    GA_ETH_IFACE=eth0 GA_NETWORK_CONF="$WORK/share/ga-network.conf" GA_UPLINK_PROBE="$WORK/bin/probe" \
    sh "$MANAGE" "$1" 2>/dev/null); RC=$?
}
flag() { sed -n 's/^GA_ETHERNET_ENABLED=//p' "$WORK/ga-env.conf" | tail -1; }
went_down() { grep -q "^ip link set eth0 down" "$WORK/act.log"; }
reason() { printf '%s' "$OUT" | jq -r .reason 2>/dev/null; }
# GA_ETHW_DUMP=<dir>: keep the real answers as fixtures for the Core side
# (greenautarky-onboarding tests/fixtures/ethernet_host_answers.json), so its
# route tests drive the shape the host really produces, not one imagined.
dump() { [ -n "${GA_ETHW_DUMP:-}" ] && { mkdir -p "$GA_ETHW_DUMP"; printf '%s\n' "$OUT" > "$GA_ETHW_DUMP/$1.json"; }; return 0; }

# ── must be ALLOWED ─────────────────────────────────────────────────────────
reset; m withdraw
[ "$RC" = 0 ] && [ "$(reason)" = ok ] && [ "$(flag)" = false ] && went_down \
  && PASS "LTE expected (default) + clean Wi-Fi: withdrawn, Ethernet down, flag false" \
  || FAIL "default LTE + clean alt" "rc=$RC out=$OUT flag=$(flag)"
dump withdraw_ok

reset; echo 'LTE_EXPECTED=true' > "$WORK/share/ga-network.conf"; m withdraw
[ "$RC" = 0 ] && [ "$(flag)" = false ] && PASS "LTE_EXPECTED=true declared + clean alt: withdrawn" || FAIL "declared true" "rc=$RC out=$OUT"

reset; printf '  export LTE_EXPECTED="TRUE"  # fm\n' > "$WORK/share/ga-network.conf"; m withdraw
[ "$RC" = 0 ] && [ "$(flag)" = false ] && PASS "quoted/upper-case/commented true is read as true" || FAIL "quoted true" "rc=$RC out=$OUT"

reset; echo false > "$WORK/probe/x"; printf 'eth0:ethernet:connected\nusb0:ethernet:connected\n' > "$WORK/devices"; echo clean > "$WORK/probe/usb0"; m withdraw
[ "$RC" = 0 ] && PASS "a clean USB-net/dongle path counts as the alternative" || FAIL "usb0 alt" "rc=$RC out=$OUT"

reset; sed -i 's/true/false/' "$WORK/ga-env.conf"; m withdraw
[ "$RC" = 0 ] && [ "$(reason)" = already_off ] && ! went_down && PASS "already off: ok, idempotent, no link action" || FAIL "already off" "rc=$RC out=$OUT"
dump withdraw_already_off

# ── must be REFUSED, and nothing touched ───────────────────────────────────
refused() { # refused <label> <expected reason>
  if [ "$RC" = 3 ] && [ "$(reason)" = "$2" ] && [ "$(flag)" = true ] && ! went_down; then PASS "$1"
  else FAIL "$1" "rc=$RC reason=$(reason) flag=$(flag) down=$(went_down && echo yes || echo no)"; fi
}
reset; echo 'LTE_EXPECTED=false' > "$WORK/share/ga-network.conf"; m withdraw
refused "no LTE declared (LTE_EXPECTED=false), alternative clean: REFUSED" no_lte
dump withdraw_no_lte
reset; echo 'LTE_MONITORING=false' > "$WORK/share/ga-network.conf"; m withdraw
refused "legacy LTE_MONITORING=false = no LTE: REFUSED" no_lte
reset; echo 'LTE_BACKEND=none' > "$WORK/share/ga-network.conf"; m withdraw
refused "legacy LTE_BACKEND=none = no LTE: REFUSED" no_lte
reset; printf 'LTE_MONITORING=false\nLTE_EXPECTED=true\n' > "$WORK/share/ga-network.conf"; m withdraw
[ "$RC" = 0 ] && PASS "an explicit LTE_EXPECTED wins over the legacy keys" || FAIL "declared wins" "rc=$RC out=$OUT"
reset; printf 'eth0:ethernet:connected\nlo:loopback:connected (externally)\n' > "$WORK/devices"; m withdraw
refused "LTE expected but NO other uplink connected: REFUSED" no_alternative_uplink
dump withdraw_no_alternative
reset; echo unclean > "$WORK/probe/wlan0"; m withdraw
refused "alternative connected but its path probe is unclean: REFUSED" no_alternative_uplink
reset; echo dead > "$WORK/probe/wlan0"; m withdraw
refused "alternative connected but dead: REFUSED" no_alternative_uplink
reset; printf 'eth0:ethernet:connected\nwlan0:wifi:connecting\n' > "$WORK/devices"; m withdraw
refused "alternative still connecting (not connected): REFUSED" no_alternative_uplink
reset; : > "$WORK/force"; m withdraw
refused "a force override holds the interface up: REFUSED" forced
dump withdraw_forced
reset; ln -s /nonexistent "$WORK/share/ga-network.conf"; m withdraw
refused "ga-network.conf is a symlink: unreadable, REFUSED (fail closed)" lte_unknown

# the file is hostile input: parsed, never sourced
reset; printf 'LTE_EXPECTED=true\n$(touch %s/PWNED)\n`touch %s/PWNED2`\n' "$WORK" "$WORK" > "$WORK/share/ga-network.conf"; m withdraw
[ ! -e "$WORK/PWNED" ] && [ ! -e "$WORK/PWNED2" ] && PASS "a hostile ga-network.conf is not executed" || FAIL "conf executed" "PWNED exists"

# the alternative dies together with Ethernet: roll back, never offline
reset; echo dead > "$WORK/probe/wlan0.after"; m withdraw
if [ "$RC" = 3 ] && [ "$(reason)" = uplink_lost_after_disable ] && [ "$(flag)" = true ] && printf '%s' "$OUT" | jq -e '.rolled_back==true' >/dev/null \
   && grep -q "^ip link set eth0 up" "$WORK/act.log"; then PASS "alternative dead after the disable: rolled back, flag true, link up again"
else FAIL "rollback" "rc=$RC out=$OUT flag=$(flag)"; fi
dump withdraw_rolled_back

# uplink-check reports, changes nothing
reset; m uplink-check
[ "$RC" = 0 ] && ! went_down && [ "$(flag)" = true ] && printf '%s' "$OUT" | jq -e '.can_withdraw==true and .reason=="ok" and .lte_expected=="true"' >/dev/null \
  && PASS "uplink-check: reports can_withdraw, touches nothing" || FAIL "uplink-check" "rc=$RC out=$OUT"
dump check_ok
reset; echo 'LTE_EXPECTED=false' > "$WORK/share/ga-network.conf"; m uplink-check
printf '%s' "$OUT" | jq -e '.can_withdraw==false and .reason=="no_lte"' >/dev/null && PASS "uplink-check: no LTE -> can_withdraw false" || FAIL "uplink-check no_lte" "$OUT"

# ── the request file: untrusted input ──────────────────────────────────────
rq() {   # rq <file-content|@symlink> ; runs the handler, result in $WORK/cfg/res.json
  rm -f "$WORK/cfg/req.json" "$WORK/cfg/res.json"
  case "$1" in @symlink) ln -s /etc/passwd "$WORK/cfg/req.json" ;; *) printf '%s' "$1" > "$WORK/cfg/req.json" ;; esac
  PATH="$WORK/bin:$PATH" ACT_LOG="$WORK/act.log" NM_DEVICES="$WORK/devices" PROBE_DIR="$WORK/probe" \
    GA_ETHREQ_FILE="$WORK/cfg/req.json" GA_ETHREQ_RESULT="$WORK/cfg/res.json" GA_ETHREQ_MANAGE="$WORKWRAP" \
    GA_SHARE_PUBLISH="$WORK/bin/publish" GA_SHARE_STAGE_DIR="$WORK/stage" sh "$REQH" >/dev/null 2>&1
}
WORKWRAP="$WORK/bin/manage"
cat > "$WORKWRAP" <<STUB
#!/bin/sh
GA_ENV_FILE="$WORK/ga-env.conf" GA_SHARE_DIR="$WORK/share" GA_SHARE_PUBLISH="$WORK/bin/publish" \
GA_FORCE_BOOT="$WORK/force" GA_GM_DATA_DIR="$WORK/gm" GA_BOARD_CONF=/nonexistent GA_LABEL_FILE=/nonexistent \
GA_ETH_IFACE=eth0 GA_NETWORK_CONF="$WORK/share/ga-network.conf" GA_UPLINK_PROBE="$WORK/bin/probe" \
exec sh "$MANAGE" "\$@"
STUB
chmod +x "$WORKWRAP"
res() { jq -r "$1" "$WORK/cfg/res.json" 2>/dev/null; }

reset; rq '{"id":"abcdef123456","action":"withdraw"}'
[ "$(res .id)" = abcdef123456 ] && [ "$(res .result.ok)" = true ] && [ "$(flag)" = false ] && [ ! -e "$WORK/cfg/req.json" ] \
  && PASS "request withdraw: answered under its own id, applied, request file consumed" || FAIL "request withdraw" "res=$(cat "$WORK/cfg/res.json" 2>&1)"
reset; echo 'LTE_EXPECTED=false' > "$WORK/share/ga-network.conf"; rq '{"id":"abcdef123456","action":"withdraw"}'
[ "$(res .result.ok)" = false ] && [ "$(res .result.reason)" = no_lte ] && [ "$(flag)" = true ] \
  && PASS "request withdraw on a no-LTE site: refused through the bridge too" || FAIL "request no_lte" "res=$(cat "$WORK/cfg/res.json" 2>&1)"
reset; sed -i 's/true/false/' "$WORK/ga-env.conf"; rq '{"id":"abcdef123456","action":"enable"}'
[ "$(res .result.ok)" = true ] && [ "$(flag)" = true ] && PASS "request enable: Ethernet on, flag true" || FAIL "request enable" "res=$(cat "$WORK/cfg/res.json" 2>&1)"
reset; rq '{"id":"abcdef123456","action":"check"}'
[ "$(res .result.can_withdraw)" = true ] && [ "$(flag)" = true ] && PASS "request check: answers, changes nothing" || FAIL "request check" "res=$(cat "$WORK/cfg/res.json" 2>&1)"
reset; rq '{"id":"abcdef123456","action":"disable"}'
[ "$(res .result.reason)" = bad_request ] && [ "$(flag)" = true ] && PASS "request with an unknown verb (disable): refused, nothing touched" || FAIL "verb" "res=$(cat "$WORK/cfg/res.json" 2>&1)"
reset; rq '{"id":"../../etc/x","action":"withdraw"}'
[ "$(res .result.reason)" = bad_request ] && [ "$(flag)" = true ] && PASS "request with a malformed id: refused" || FAIL "id" "res=$(cat "$WORK/cfg/res.json" 2>&1)"
reset; rq 'not json'
[ "$(res .result.reason)" = bad_request ] && PASS "request that is not JSON: refused" || FAIL "garbage" "res=$(cat "$WORK/cfg/res.json" 2>&1)"
reset; rq "{\"id\":\"abcdef123456\",\"action\":\"withdraw\",\"pad\":\"$(head -c 3000 /dev/zero | tr '\0' x)\"}"
[ "$(res .result.reason)" = bad_request ] && [ "$(flag)" = true ] && PASS "oversized request: refused" || FAIL "size" "res=$(cat "$WORK/cfg/res.json" 2>&1)"
reset; rq @symlink
[ "$(res .result.reason)" = bad_request ] && [ ! -e "$WORK/cfg/req.json" ] && [ ! -L "$WORK/cfg/req.json" ] && PASS "request that is a symlink: refused, not followed, removed" || FAIL "symlink" "res=$(cat "$WORK/cfg/res.json" 2>&1)"

echo "ethernet_withdraw: $pass passed, $fail failed"
[ "$fail" = 0 ] && [ "$pass" -gt 0 ]
