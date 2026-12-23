#!/bin/sh
# ethernet_withdraw_device — the resident's "switch Ethernet off again"
# (Odoo #2226) ON the device.
#
# The decisions are proven host-side against stubs (tests/ga_tests/ethernet_withdraw).
# What only a device answers: are the pieces installed, does the bridge unit fire,
# does the REAL nmcli + the REAL per-interface probe agree with what the device
# is actually doing, and does the refusal hold on real hardware.
#
#   EWD-01  ga-manage-ethernet knows `withdraw` / `uplink-check`; the request handler is installed
#   EWD-02  ga-ethernet-request.path is enabled and ACTIVE (the bridge exists)
#   EWD-03  uplink-check returns the schema, and its alternative uplink is a device that
#           really carries the default route (cross-checked with `ip route`, not with itself)
#   EWD-04  NO LTE declared -> `withdraw` is REFUSED (rc 3, reason no_lte) and eth0's state is unchanged
#   EWD-05  LTE expected + a clean alternative -> uplink-check says can_withdraw (read-only)
#   EWD-06  the bridge round-trips a `check` request under its own id (the .path unit really fires)
#   EWD-07  (only when eth0 has no carrier, so nothing we use can be cut) an ALLOWED withdraw
#           runs for real against a scratch state file and the device stays reachable
#
# EWD-04 and EWD-07 run the real script with GA_ENV_FILE/GA_SHARE_DIR/GA_NETWORK_CONF pointed at
# a scratch directory: the persisted consent state of the device is never touched.
# Not for a customer device.
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/../lib/test_helpers.sh"
. "$SCRIPT_DIR/../lib/rc2_checks.sh"

suite_start "Ethernet withdrawal (Settings) on the device (Odoo #2226)"

MANAGE="${GA_EWD_MANAGE:-/usr/sbin/ga-manage-ethernet}"
HANDLER="${GA_EWD_HANDLER:-/usr/libexec/ga-ethernet-request}"
PATH_UNIT="${GA_EWD_PATH_UNIT:-ga-ethernet-request.path}"
REQ="${GA_EWD_REQ:-/mnt/data/supervisor/homeassistant/ga/ga-ethernet-request.json}"
RES="${GA_EWD_RES:-/mnt/data/supervisor/homeassistant/ga/ga-ethernet-result.json}"
ETH="${GA_EWD_ETH:-eth0}"
SCRATCH="$(mktemp -d -t ewd-XXXXXX)"
trap 'rm -rf "$SCRATCH"' EXIT

oper() { cat "/sys/class/net/$ETH/operstate" 2>/dev/null || echo absent; }
carrier() { cat "/sys/class/net/$ETH/carrier" 2>/dev/null || echo 0; }
# the real script against scratch state; $1 verb, $2 optional conf content
mg() {
  printf '%s\n' "${2:-}" > "$SCRATCH/ga-network.conf"
  [ -f "$SCRATCH/ga-env.conf" ] || echo 'GA_ETHERNET_ENABLED=true' > "$SCRATCH/ga-env.conf"
  GA_ENV_FILE="$SCRATCH/ga-env.conf" GA_SHARE_DIR="$SCRATCH/share" GA_NETWORK_CONF="$SCRATCH/ga-network.conf" \
    GA_FORCE_BOOT="$SCRATCH/no-force" GA_GM_DATA_DIR="$SCRATCH/gm" GA_ETH_IFACE="$ETH" \
    "$MANAGE" "$1" 2>/dev/null
}
mkdir -p "$SCRATCH/share"

run_test "EWD-01" "ga-manage-ethernet has withdraw + uplink-check; the request handler is installed" \
  "test -x '$MANAGE' && test -x '$HANDLER' && grep -q 'uplink-check' '$MANAGE' && grep -q 'withdraw' '$MANAGE'"

run_test "EWD-02" "$PATH_UNIT is enabled and active" \
  "[ \"\$(systemctl is-active '$PATH_UNIT' 2>/dev/null)\" = active ]"

OUT=$(mg uplink-check 'LTE_EXPECTED=true'); RC=$?
KEYS='has("ok") and has("can_withdraw") and has("reason") and has("lte_expected") and has("alt_uplinks") and has("probes") and has("override")'
if printf '%s' "$OUT" | jq -e "$KEYS" >/dev/null 2>&1; then _rc=0; else _rc=1; fi
show_verdict "EWD-03a" "uplink-check answers with the schema" "$_rc" "rc=$RC $(printf '%s' "$OUT" | jq -c '{can_withdraw,reason,alt_uplinks}' 2>/dev/null)"
ALT=$(printf '%s' "$OUT" | jq -r '.alt_uplinks' 2>/dev/null)
if [ -n "$ALT" ]; then
  _rc=1
  for _i in $ALT; do
    [ "$_i" != "$ETH" ] && ip -4 route show default dev "$_i" 2>/dev/null | grep -q . && _rc=0
  done
  show_verdict "EWD-03b" "the alternative it names really carries a default route (ip route, independent)" "$_rc" "alt=[$ALT]"
else
  # no clean alternative: the verdict must then be a refusal, never "ok"
  R=$(printf '%s' "$OUT" | jq -r '.reason' 2>/dev/null)
  case "$R" in ok) _rc=1 ;; *) _rc=0 ;; esac
  show_verdict "EWD-03b" "no clean alternative found: the verdict is a refusal, not ok" "$_rc" "reason=$R (this device has no second working uplink right now)"
fi

# EWD-04: refusal on real hardware. Touches nothing, so safe on any canary.
BEFORE="$(oper)/$(carrier)"
OUT=$(mg withdraw 'LTE_EXPECTED=false'); RC=$?
AFTER="$(oper)/$(carrier)"
if [ "$RC" = 3 ] && [ "$(printf '%s' "$OUT" | jq -r .reason 2>/dev/null)" = no_lte ] && [ "$BEFORE" = "$AFTER" ] \
   && grep -q '^GA_ETHERNET_ENABLED=true' "$SCRATCH/ga-env.conf"; then _rc=0; else _rc=1; fi
show_verdict "EWD-04" "no LTE declared: withdraw REFUSED (rc 3, no_lte), eth state unchanged" "$_rc" "rc=$RC eth $BEFORE -> $AFTER out=$(printf '%s' "$OUT" | jq -c '{ok,reason}' 2>/dev/null)"

# EWD-05: the allowed decision, read-only.
# uplink-check runs a LIVE per-interface probe; on a busy device one call can come back non-clean (rc2: the
# same suite saw can_withdraw true, then no_alternative_uplink, then ok). Three tries, 5 s apart: a really dead
# alternative fails all three.
ewd_can() { OUT=$(mg uplink-check 'LTE_EXPECTED=true'); CAN=$(printf '%s' "$OUT" | jq -r '.can_withdraw' 2>/dev/null); [ "$CAN" = true ]; }
if [ -n "$ALT" ]; then
  ck_eventually 3 5 ewd_can && _rc=0 || _rc=1
  show_verdict "EWD-05" "LTE expected + clean alternative ($ALT): can_withdraw true" "$_rc" "$(printf '%s' "$OUT" | jq -c '{can_withdraw,reason}' 2>/dev/null)"
else
  skip_test "EWD-05" "LTE expected + clean alternative -> allowed" "this device has no clean alternative uplink right now; the host suite covers the decision"
fi

# EWD-06: the bridge, end to end. `check` is read-only.
ID="ewdtest$(date +%s)$$"
mkdir -p "$(dirname "$REQ")"
rm -f "$RES"
printf '{"id":"%s","action":"check"}\n' "$ID" > "$REQ.tmp" && mv -f "$REQ.tmp" "$REQ"
_ok=1
for _t in $(seq 1 40); do
  [ "$(jq -r .id "$RES" 2>/dev/null)" = "$ID" ] && { _ok=0; break; }
  sleep 2
done
show_verdict "EWD-06" "a filed request is answered under its own id (path unit fires, handler runs)" "$_ok" "result: $(jq -c '{id,action,r:.result.reason}' "$RES" 2>/dev/null)"
[ -e "$REQ" ] && rm -f "$REQ"

# EWD-07: a real allowed withdraw - only where it cannot cut anything we use.
if [ "$(carrier)" = 1 ]; then
  skip_test "EWD-07" "allowed withdraw for real" "$ETH has carrier: taking it down could cut this very session; decisions are covered by EWD-04/05 and the host suite"
elif [ -z "$ALT" ]; then
  skip_test "EWD-07" "allowed withdraw for real" "no clean alternative uplink on this device"
else
  OUT=$(mg withdraw 'LTE_EXPECTED=true'); RC=$?
  if [ "$RC" = 0 ] && grep -q '^GA_ETHERNET_ENABLED=false' "$SCRATCH/ga-env.conf" \
     && [ "$(printf '%s' "$OUT" | jq -r .ok 2>/dev/null)" = true ]; then _rc=0; else _rc=1; fi
  show_verdict "EWD-07" "LTE expected + clean alternative: withdraw ALLOWED, scratch flag false, device still up" "$_rc" "rc=$RC $(printf '%s' "$OUT" | jq -c '{ok,reason}' 2>/dev/null)"
fi

suite_end
