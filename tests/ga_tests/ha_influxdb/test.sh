#!/bin/sh
# HA Core -> device-local InfluxDB: does Core actually WRITE into ga_homeassistant_db?
#
# BOSv1.4.0-rc2: nothing configured Home Assistant Core's InfluxDB integration,
# so Core wrote nothing into ga_homeassistant_db — the database ga_hmvapp_addon
# and ga_default_addon read room temperatures from (measurement "°C"). The fix
# is ga_manager's `ha_influxdb` reconciler (0.221.0): on Core 2026.8 the
# integration is a CONFIG ENTRY (YAML connection keys are imported once and
# then ignored), created through Core's own config flow.
#
#   HAIX-01  Core holds ONE influxdb config entry for ga_homeassistant_db as
#            ga_ha_influx_user (read from Core's own .storage, host side).
#   HAIX-02  the OUTCOME: Core writes. Proof is either
#            (a) Core's newest "°C" point is no more than 15 min behind Core's
#            newest °C state update (Core writes on a state CHANGE, so the
#            reference is Core's own state machine: a flat whose temperatures did
#            not change is not stale), or
#            (b) ANY measurement holds a point of Core's shape (tag "domain") that
#            is younger than 15 min AND newer than Core's current start - a
#            device whose only °C entity reports hourly writes correctly and
#            fails (a). Neither = FAIL; no point at all is the rc2 shape.
#            (b) never excuses a missed °C change: if a °C state changed at
#            least 900 s after Core's start and at least 120 s ago, and the
#            newest "°C" point is missing or more than 120 s older than that
#            change, HAIX-02 FAILS. The 900 s cover states that Core restores
#            before its InfluxDB listener runs.
#            Queried as Core's own entry credential, read from .storage into
#            shell variables and handed to curl via --data-urlencode — never
#            echoed; every message is built from the response.
#
# Run AFTER converge. HAIX-02 waits (bounded, GA_HAIX_WAIT_S, default 900 s)
# for a point to appear — a freshly created entry writes on the next change —
# and on timeout asserts anyway, so "never wrote" fails loudly.
#
# Host tools: docker, jq (BR2_PACKAGE_JQ=y, built WITHOUT oniguruma: no
# test()/match(); startswith/contains/fromdateiso8601 only), curl, date +%s.
#
# Fixture run (no device): selftest.sh drives THIS script over fixtures/ with a
# docker/curl shim; overrides GA_HAIX_HA_DIR, GA_HAIX_TMP, GA_HAIX_WAIT_S,
# GA_HAIX_NOW (epoch seconds).
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/../lib/test_helpers.sh"
set -u

suite_start "HA Core InfluxDB integration (Core writes into ga_homeassistant_db)"

HA_DIR="${GA_HAIX_HA_DIR:-/mnt/data/supervisor/homeassistant}"
ENTRIES="$HA_DIR/.storage/core.config_entries"
TMP_DIR="${GA_HAIX_TMP:-/tmp}"
STATES="$TMP_DIR/ga-haix-celsius.json"
WAIT_S="${GA_HAIX_WAIT_S:-900}"
INFLUX_URL="http://127.0.0.1:8086"     # ga_influxdbv1 maps 8086/tcp onto the host
DB="ga_homeassistant_db"
USER_WANT="ga_ha_influx_user"
LAG_MAX_S=900
START_GRACE_S=900   # a °C change earlier than this after Core's start proves nothing
SETTLE_S=120        # a change younger than this may still be on its way

ctr_of() { ga_ctr_of "$1"; }   # app_ (BOSv1.6) or addon_ (BOSv1.5.x), see lib/test_helpers.sh

# --- HAIX-01: the entry ------------------------------------------------------
entry_line() {
  jq -r '[.data.entries[]? | select(.domain == "influxdb")]
         | "\(length) \(.[0].data.database // "-") \(.[0].data.username // "-") \(.[0].data.api_version // "1")"' \
     "$ENTRIES" 2>/dev/null
}
haix01() {
  [ -s "$ENTRIES" ] || { echo "$ENTRIES missing or empty"; return 1; }
  set -- $(entry_line)
  [ "${1:-0}" -ge 1 ] || { echo "no influxdb config entry in Core — Core writes nothing into $DB (the rc2 shape)"; return 1; }
  [ "$1" -eq 1 ] || { echo "$1 influxdb entries (single_config_entry integration)"; return 1; }
  [ "$4" = "1" ] || { echo "entry is InfluxDB API v$4, not the device-local 1.x"; return 1; }
  [ "$2" = "$DB" ] || { echo "entry writes into '$2', not $DB"; return 1; }
  [ "$3" = "$USER_WANT" ] || { echo "entry authenticates as '$3', not $USER_WANT"; return 1; }
  echo "one influxdb entry -> $DB as $USER_WANT"
}
run_test_show "HAIX-01" "Core has one InfluxDB config entry -> $DB as $USER_WANT" 'haix01'

# --- Core's °C entities, through ga_manager (it holds the SUPERVISOR_TOKEN) ---
: > "$STATES"
GM="$(ctr_of ga_manager)"
ga_require_addons HAIX ga_manager ga_influxdbv1   # missing = FAIL, not skip
if [ -n "$GM" ]; then
  docker exec "$GM" sh -c \
    'curl -fsS -m 20 -H "Authorization: Bearer $SUPERVISOR_TOKEN" http://supervisor/core/api/states' 2>/dev/null \
    | jq -c '[ .[] | select((.attributes.unit_of_measurement // "") == "°C")
                   | select(.state != "unknown" and .state != "unavailable" and .state != "")
                   | {entity_id, last_updated} ]' > "$STATES" 2>/dev/null \
    || : > "$STATES"
fi
CELSIUS=$(jq 'length' "$STATES" 2>/dev/null || echo 0)
# HA writes "2026-10-05T11:56:00.123456+00:00"; jq's fromdateiso8601 wants
# "…Z" without fractions. last_updated is always UTC.
CORE_NEWEST=$(jq -r 'map(.last_updated[0:19] + "Z" | fromdateiso8601) | max // empty' "$STATES" 2>/dev/null)

entry_cred() {
  _iu=$(jq -r '[.data.entries[]? | select(.domain == "influxdb")][0].data.username // empty' "$ENTRIES" 2>/dev/null)
  _ip=$(jq -r '[.data.entries[]? | select(.domain == "influxdb")][0].data.password // empty' "$ENTRIES" 2>/dev/null)
  [ -n "$_iu" ] && [ -n "$_ip" ]
}
core_start() {   # epoch of Core's current start; empty when unreadable
  docker inspect -f '{{.State.StartedAt}}' homeassistant 2>/dev/null \
    | jq -R -r '.[0:19] + "Z" | fromdateiso8601' 2>/dev/null
}
# fresh_any - "<epoch> <measurement>" of the newest point Core wrote since it
# started and within LAG_MAX_S; rc 1 and no output when there is none (or Core's
# start time is unreadable: a point from before the start proves nothing).
fresh_any() {
  _start=$(core_start)
  [ -n "$_start" ] || return 1
  entry_cred || return 1
  _body=$(curl -s -m 15 -G "$INFLUX_URL/query" \
            --data-urlencode "u=$_iu" --data-urlencode "p=$_ip" \
            --data-urlencode "db=$DB" --data-urlencode "epoch=s" \
            --data-urlencode "q=SELECT * FROM /.*/ WHERE time > now() - ${LAG_MAX_S}s AND \"domain\" != '' ORDER BY time DESC LIMIT 1" 2>/dev/null)
  unset _iu _ip
  _now="${GA_HAIX_NOW:-$(date +%s)}"
  _best=$(printf '%s' "$_body" | jq -r --argjson since "$_start" --argjson min "$((_now - LAG_MAX_S))" '
            [ .results[0].series[]? | {n: .name, t: .values[0][0]} | select(.t >= $since and .t >= $min) ]
            | max_by(.t) // empty | "\(.t) \(.n)"' 2>/dev/null)
  [ -n "$_best" ] && printf '%s\n' "$_best"
}
newest_point() {
  entry_cred || return 1
  _body=$(curl -s -m 15 -G "$INFLUX_URL/query" \
            --data-urlencode "u=$_iu" --data-urlencode "p=$_ip" \
            --data-urlencode "db=$DB" --data-urlencode "epoch=s" \
            --data-urlencode 'q=SELECT * FROM "°C" ORDER BY time DESC LIMIT 1' 2>/dev/null)
  unset _iu _ip
  printf '%s' "$_body" | jq -r '.results[0].series[0].values[0][0] // empty' 2>/dev/null
}
# celsius_missed - rc 0 and a message when a °C change that Core had to write is
# not in the database. rc 1 otherwise, also when that cannot be told (no entry,
# Core's start unreadable, no change old enough): the checks in haix02 decide.
celsius_missed() {
  entry_cred || return 1
  unset _iu _ip
  _start=$(core_start)
  [ -n "$_start" ] || return 1
  _now="${GA_HAIX_NOW:-$(date +%s)}"
  _u=$(jq -r --argjson lo "$((_start + START_GRACE_S))" --argjson hi "$((_now - SETTLE_S))" '
         [ .[] | .last_updated[0:19] + "Z" | fromdateiso8601 | select(. >= $lo and . <= $hi) ]
         | max // empty' "$STATES" 2>/dev/null)
  [ -n "$_u" ] || return 1
  _pt=$(newest_point)
  case "$_pt" in
    ''|*[!0-9]*) ;;
    *) [ "$_pt" -lt "$((_u - SETTLE_S))" ] || return 1 ;;
  esac
  echo "a °C change Core had to write is missing: a °C state changed $(( (_now - _u) / 60 )) min ago, the newest \"°C\" point in $DB is older or absent"
}
haix02() {
  if _miss=$(celsius_missed); then echo "$_miss"; return 1; fi
  if _msg=$(haix02_celsius); then echo "$_msg"; return 0; fi
  # the fallback is only for states restored before the influx listener ran
  _s=$(core_start)
  if [ -n "$_s" ] && [ "${CORE_NEWEST:-0}" -lt "$((_s + START_GRACE_S))" ] && _any=$(fresh_any); then
    echo "Core writes: fresh \"${_any#* }\" point since Core's start (°C check alone: $_msg)"
    return 0
  fi
  echo "$_msg; and no point of any measurement written by Core in the last $((LAG_MAX_S / 60)) min since its start"
  return 1
}
haix02_celsius() {
  [ -n "$CORE_NEWEST" ] || { echo "Core's newest °C update unreadable"; return 1; }
  entry_cred || { echo "Core has no InfluxDB entry — it cannot have written (the rc2 shape)"; return 1; }
  unset _iu _ip
  _pt=$(newest_point)
  case "$_pt" in
    ''|*[!0-9]*) echo "no \"°C\" point in $DB although Core has $CELSIUS °C entities — Core is not writing"; return 1 ;;
  esac
  _lag=$(( CORE_NEWEST - _pt ))
  [ "$_lag" -lt 0 ] && _lag=0
  if [ "$_lag" -gt "$LAG_MAX_S" ]; then
    echo "newest \"°C\" point is $((_lag / 60)) min behind Core's newest °C update (max $((LAG_MAX_S / 60)))"
    return 1
  fi
  echo "newest \"°C\" point ${_lag}s behind Core's newest °C update ($CELSIUS °C entities)"
}
H02_DESC="Core writes into $DB: \"°C\" point up with Core's °C state, or any fresh point of Core's since its start"
if [ -z "$GM" ]; then
  run_test_show "HAIX-02" "$H02_DESC" 'echo "ga_manager container not running — Core states unreadable"; false'
elif [ "${CELSIUS:-0}" -eq 0 ]; then
  skip_test "HAIX-02" "$H02_DESC" "no °C entity in Core — nothing for Core to write"
elif [ -z "$(ctr_of ga_influxdbv1)" ]; then
  skip_test "HAIX-02" "$H02_DESC" "ga_influxdbv1 absent (HAIX-REQ-ga_influxdbv1 FAILS)"
elif ! command -v curl >/dev/null 2>&1; then
  skip_test "HAIX-02" "$H02_DESC" "curl absent on the host"
else
  run_test_ready "HAIX-02" "$H02_DESC" 'haix02' "$WAIT_S" 'haix02'
fi

suite_end
