#!/bin/sh
# zigbee_new_models — are a paired SONOFF TRV-ZBT (valve) and SNZB-02UL (e-ink
# T/H sensor) integrated like a TRVZB / SNZB-02D (Odoo #2225)?
#
#   ZNM-01  every paired TRV-ZBT / SNZB-02UL that sits in an HA area has a row in
#           /share/ga-rooms.json with the sensor_type the heating add-ons filter
#           on (valve / T&H sensor). A model missing from ga_manager's
#           MODEL_SENSOR_TYPE is skipped from that file: the room engine never
#           sees the device. Not placed in an area -> SKIP (nothing to assert).
#   ZNM-02  a paired TRV-ZBT is not reported silent by ga.valve_mqtt_freshness
#           (before the change it was crit for as long as the device was paired:
#           the check only knew the TRVZB's valve_opening_degree), and its
#           climate entity is not unavailable.
#   ZNM-03  a paired SNZB-02UL reports fresh: sensor.<ieee>_temperature is
#           numeric and was updated within ZNM_FRESH_S (default 2 h).
#
# Outcome checks against Core and the health engine, never a container state.
# No device paired -> every test SKIPs with that reason. Coverage is asserted:
# a model that IS paired but whose entities cannot be read FAILS.
#
# Overrides, fixture runs only (selftest.sh next to this file):
#   GA_ZNM_HA_DIR   GA_ZNM_SHARE   GA_ZNM_STATES   GA_ZNM_HEALTH   GA_ZNM_NOW
# Host tools: jq (BusyBox build WITHOUT oniguruma: no test()/sub()/match()),
# docker, date (no `date -d`: compare epoch seconds).
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/../lib/test_helpers.sh"
set -u
(set -o pipefail 2>/dev/null) && set -o pipefail

suite_start "Zigbee new models (SONOFF TRV-ZBT valve, SNZB-02UL e-ink T/H sensor)"

HA_DIR="${GA_ZNM_HA_DIR:-/mnt/data/supervisor/homeassistant}"
SHARE="${GA_ZNM_SHARE:-/mnt/data/supervisor/share/ga-rooms.json}"
FRESH_S="${ZNM_FRESH_S:-7200}"
TMP_DIR="${TMPDIR:-/tmp}"
STATES="$TMP_DIR/ga-znm-states.json"
HEALTH="$TMP_DIR/ga-znm-health.json"
DB="$HA_DIR/zigbee2mqtt/database.db"
DEVICE_REG="$HA_DIR/.storage/core.device_registry"
VALVE_TYPE="Zigbee thermostatic radiator valve"
SENSOR_TYPE="Temperature and humidity sensor"

GM="$(docker ps --format '{{.Names}}' 2>/dev/null | grep -E '^(addon|app)_.*_ga_manager$' | head -1)"

if [ -n "${GA_ZNM_STATES:-}" ]; then cp "$GA_ZNM_STATES" "$STATES"; else
  : > "$STATES"
  [ -n "$GM" ] && docker exec "$GM" sh -c \
    'curl -fsS -m 20 -H "Authorization: Bearer $SUPERVISOR_TOKEN" http://supervisor/core/api/states' 2>/dev/null \
    | jq -c '[ .[] | select(.entity_id | startswith("climate.0x") or startswith("sensor.0x")) ]' > "$STATES" 2>/dev/null \
    || : > "$STATES"
fi
if [ -n "${GA_ZNM_HEALTH:-}" ]; then cp "$GA_ZNM_HEALTH" "$HEALTH"; else
  : > "$HEALTH"
  [ -n "$GM" ] && docker exec "$GM" sh -c \
    'curl -fsS -m 20 -H "Authorization: Bearer $(cat /data/auth.token)" http://127.0.0.1:8099/health' \
    > "$HEALTH" 2>/dev/null || true
fi
NOW="${GA_ZNM_NOW:-$(date -u +%s)}"

# ieees of one z2m model from database.db (newline-delimited JSON; corrupt lines ignored)
ieees_of() {
  [ -s "$DB" ] || return 0
  jq -R -r --arg m "$1" 'fromjson? | select(.modelId == $m) | .ieeeAddr' "$DB" 2>/dev/null
}
TRV_LIST="$(ieees_of TRV-ZBT)"
SNZ_LIST="$(ieees_of SNZB-02UL)"

# area of a device (registry join on the mqtt identifier), empty when unplaced
area_of() {
  [ -s "$DEVICE_REG" ] || return 0
  jq -r --arg id "zigbee2mqtt_$1" '[ .data.devices[] | select(any(.identifiers[]?; .[1] == $id)) | .area_id ] | first // empty' "$DEVICE_REG" 2>/dev/null
}

# check_row <ieee> <expected sensor_type> -> 0 when ga-rooms.json maps it
row_ok() {
  [ -s "$SHARE" ] || { echo "$1: $SHARE missing or empty"; return 1; }
  _t=$(jq -r --arg i "$1" '[ .sensors[] | select(.sensor_id == $i) | .sensor_type ] | first // empty' "$SHARE" 2>/dev/null)
  [ -n "$_t" ] || { echo "$1: placed in an area but absent from ga-rooms.json (model not in MODEL_SENSOR_TYPE?)"; return 1; }
  [ "$_t" = "$2" ] || { echo "$1: sensor_type '$_t', expected '$2'"; return 1; }
  echo "$1: $_t"
}

# --- ZNM-01 -----------------------------------------------------------------
Z1_DESC="every placed TRV-ZBT / SNZB-02UL is a classified row in /share/ga-rooms.json"
if [ -z "$TRV_LIST$SNZ_LIST" ]; then
  skip_test "ZNM-01" "$Z1_DESC" "no TRV-ZBT / SNZB-02UL paired on this device"
else
  _rc=0; _n=0; _msg=""; _unplaced=""
  for i in $TRV_LIST; do
    a=$(area_of "$i"); [ -n "$a" ] || { _unplaced="$_unplaced $i"; continue; }
    _n=$((_n+1)); m=$(row_ok "$i" "$VALVE_TYPE") || _rc=1; _msg="$_msg
        $m"
  done
  for i in $SNZ_LIST; do
    a=$(area_of "$i"); [ -n "$a" ] || { _unplaced="$_unplaced $i"; continue; }
    _n=$((_n+1)); m=$(row_ok "$i" "$SENSOR_TYPE") || _rc=1; _msg="$_msg
        $m"
  done
  if [ "$_n" -eq 0 ]; then
    skip_test "ZNM-01" "$Z1_DESC" "paired but not placed in any area yet (not asserted): $_unplaced"
  else
    show_verdict "ZNM-01" "$Z1_DESC" "$_rc" "$_n device(s) inspected:$_msg"
  fi
fi

# --- ZNM-02 -----------------------------------------------------------------
Z2_DESC="a paired TRV-ZBT is not silent for ga.valve_mqtt_freshness and its climate entity is live"
if [ -z "$TRV_LIST" ]; then
  skip_test "ZNM-02" "$Z2_DESC" "no TRV-ZBT paired on this device"
else
  _rc=0; _msg=""
  [ -s "$HEALTH" ] || { _rc=1; _msg="$_msg health report unreadable (ga_manager /health);"; }
  if [ -s "$HEALTH" ]; then
    _hs=$(jq -r '[ .checks[]? | select(.name == "ga.valve_mqtt_freshness") | .state ] | first // "absent"' "$HEALTH" 2>/dev/null)
    [ "$_hs" = "ok" ] || { _rc=1; _msg="$_msg ga.valve_mqtt_freshness=$_hs;"; }
    for i in $TRV_LIST; do
      _named=$(jq -r --arg i "$i" '[ .checks[]? | select(.name == "ga.valve_mqtt_freshness") | .details.silent[]? | select(.ieee == $i) ] | length' "$HEALTH" 2>/dev/null)
      [ "${_named:-0}" -eq 0 ] || { _rc=1; _msg="$_msg $i reported silent;"; }
    done
  fi
  for i in $TRV_LIST; do
    _cs=$(jq -r --arg e "climate.$i" '[ .[] | select(.entity_id == $e) | .state ] | first // "absent"' "$STATES" 2>/dev/null)
    case "$_cs" in absent|unavailable|unknown|"") _rc=1; _msg="$_msg climate.$i=$_cs;" ;; esac
  done
  show_verdict "ZNM-02" "$Z2_DESC" "$_rc" "${_msg:- freshness ok, climate entity live}"
fi

# --- ZNM-03 -----------------------------------------------------------------
Z3_DESC="a paired SNZB-02UL reports a numeric temperature updated within ${FRESH_S}s"
if [ -z "$SNZ_LIST" ]; then
  skip_test "ZNM-03" "$Z3_DESC" "no SNZB-02UL paired on this device"
else
  _rc=0; _msg=""
  for i in $SNZ_LIST; do
    _v=$(jq -r --arg e "sensor.${i}_temperature" '[ .[] | select(.entity_id == $e) | (.state + " " + .last_updated[0:19]) ] | first // "absent"' "$STATES" 2>/dev/null)
    _val=${_v%% *}; _ts=${_v#* }
    if [ "$_v" = "absent" ]; then _rc=1; _msg="$_msg $i: no temperature entity;"; continue; fi
    case "$_val" in ''|*[!0-9.-]*) _rc=1; _msg="$_msg $i: state '$_val' is not numeric;"; continue ;; esac
    _age=$(printf '%s\n' "$_ts" | jq -R -r --argjson now "$NOW" '(. + "Z" | fromdateiso8601) as $t | ($now - $t)' 2>/dev/null)
    case "$_age" in ''|*[!0-9-]*) _rc=1; _msg="$_msg $i: cannot age '$_ts';"; continue ;; esac
    [ "$_age" -le "$FRESH_S" ] || { _rc=1; _msg="$_msg $i: last update ${_age}s ago;"; continue; }
    _msg="$_msg $i: ${_val} C, ${_age}s old;"
  done
  show_verdict "ZNM-03" "$Z3_DESC" "$_rc" "$_msg"
fi

rm -f "$STATES" "$HEALTH"
suite_end
