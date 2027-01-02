#!/bin/sh
# Heating — does the device show the OUTCOMES ADR-0021 decided, measured on the
# device itself (Core's state machine, the z2m log, the add-on logs)?
#
# ADR-0021 (ga-ihost-docs, number reserved 2026-09-03) — heating responsibilities:
#   * control AND valve calibration live in the Home Assistant custom component
#     ga_heating (one room entity per area with a TRV);
#   * the add-ons (ga_hmvapp_addon, ga_default_addon) are DATA PRODUCERS — they
#     read the valves and write InfluxDB rows, they do not drive the valves;
#   * exactly ONE sender on each valve — with ONE field carved out (ADR-0021
#     amendment 2026-12-08, ADR-0053 §13.11.1): ga_manager's profile_apply writes
#     the TRVZB firmware frost floor `frost_protection_temperature`; ga_heating
#     stays the only writer of everything else (HEAT-05 polices both halves).
#
# Every test here asks the device for an OUTCOME, never for a version string or a
# "started" container (global rule 66: a started container can be crash-looping
# behind that green). What was measured, and where it was red:
#   HEAT-02  K31 rc22, 2026-09-03: ga_hmvapp_addon 1.7.1 produced 22 messages per
#            valve on zigbee2mqtt/<ieee>/set in 8 minutes ("Published state
#            request to zigbee2mqtt/<ieee>/set" every ~20 s) — two senders on
#            every valve, the exact state ADR-0021 forbids. Threshold: <= 2 per
#            valve per 10 min (ga_heating's own tick + one resident change).
#   HEAT-04  2026-08-27 defect class (ga-heating #27, released as 0.2.1): the
#            resident's mode choice never reached the state machine — the room
#            entity showed the mode, the store never held it, and a restart lost
#            it. The discriminator is auto<->heat, never via off (a room whose
#            valves are all off answers `off` without any decision on record).
#   HEAT-03  ga_heating 0.4.0 (shipped 2026-09-03, shape confirmed on K31) exposes
#            `calibration: {<valve>: {offset, written_at, source, reason}}` on the
#            room entity; `source` is "hmvapp" or "default" (null before the
#            first write). A device still on < 0.4.0 is RED here — deliberately:
#            it is the "not yet delivered" line, not a flake.
#   HEAT-05  ga_hmvapp_addon 1.7.1 prints only the TOPIC of its publishes, not the
#            payload, so a setpoint write would be invisible to a log grep; the
#            test therefore also counts every `/set` publish it sees and reports
#            the coverage (rule 9: a grep over zero lines proves nothing).
#            Widened 2026-12-09 to ga_manager, whose write line has a different
#            shape (`profile-apply: <valve> <- {...}`, no /set topic); see HEAT-05.
#   HEAT-06/07/08  the heating decision contract v1 (ADR-0021 §3): the closed
#            decision engine (ga_hmvapp_addon >= 2.0.0) publishes ONE
#            sensor.hm_<ieee>_desired_offset per valve in a room with a dedicated
#            sensor (contract=1, valid_until), writes one gd_data.hm_liveness row
#            per room per 60 s cycle, and holds ONE long-lived MQTT client
#            (ga_hmvapp_decisions). Red-proof state: hmvapp 1.7.1 opened a NEW
#            broker connection for every read and write — several per valve per
#            3-second cycle (K31 rc22, 2026-09-03) — and wrote no liveness at all.
#
# Run on a PROVISIONED, COMMISSIONED device (paired TRVs, areas assigned). On a
# device without a single TRV every test SKIPs with that reason — an
# uncommissioned device has no heating outcome to assert.
#
# Host tools used: docker, jq (BR2_PACKAGE_JQ=y on ihost — built WITHOUT oniguruma:
# no test()/match()/sub(); use startswith/endswith/contains only — K31 rc22, 2026-09-03),
# grep, sed, sort, uniq, cut, date (BusyBox: no `date -d`, so ISO-8601 UTC
# stamps are compared as STRINGS on their first 19 characters), curl (HEAT-07;
# SKIP with the reason when absent).
#
# Fixture run (no device): selftest.sh next to this file drives THIS script over
# fixtures/ with a docker/curl shim; the overrides it uses are GA_HEAT_HA_DIR,
# GA_HEAT_ADDON_DATA and GA_HEAT_TMP. Nothing else is fixture-aware.
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/../lib/test_helpers.sh"

# The other device suites run under plain BusyBox sh without -u/pipefail; -u is
# safe here (every variable is initialised), pipefail is enabled only where the
# shell has it (BusyBox ash does; dash on a laptop does not).
set -u
(set -o pipefail 2>/dev/null) && set -o pipefail

suite_start "Heating (ADR-0021 outcomes: ga_heating owns control + calibration, one sender per valve)"

HA_DIR="${GA_HEAT_HA_DIR:-/mnt/data/supervisor/homeassistant}"   # override only for fixture runs
ENTITY_REG="$HA_DIR/.storage/core.entity_registry"
DEVICE_REG="$HA_DIR/.storage/core.device_registry"
HEATING_STORE="$HA_DIR/.storage/ga_heating"
ADDON_DATA="${GA_HEAT_ADDON_DATA:-${GA_T_DATA_ROOT}}"   # <repo>_<slug>/options.json, host side
TMP_DIR="${GA_HEAT_TMP:-/tmp}"
STATES="$TMP_DIR/ga-heat-states.json"  # climate.* + number.* + sensor.hm_* only, a few KB
SET_COUNTS="$TMP_DIR/ga-heat-set-counts.txt"
SET_WINDOW="10m"                       # HEAT-05/08: log windows (add-on + broker logs)
SET_MAX_PER_VALVE=2
ENGINE_SLUG="ga_hmvapp_addon"          # the decision engine, >= 2.0.0 speaks contract v1
ENGINE_MIN_UP_MIN=15                   # HEAT-06: younger than this = no cycle has necessarily run
ENGINE_CLIENT_PREFIX="ga_hmvapp"       # its one MQTT client id is ga_hmvapp_decisions
MQTT_CONNECT_MAX=10                    # HEAT-08: connects allowed per SET_WINDOW (reconnects on broker restart only)
LIVENESS_WINDOW="5m"                   # HEAT-07: one row per room per 60 s cycle
INFLUX_URL="http://127.0.0.1:8086"     # ga_influxdbv1 maps 8086/tcp:8086 onto the host (store config.yaml:31)
INFLUX_DB="gd_data"

# Supervisor names add-on containers app_<hash>_<slug> (addon_ before 2026.10).
ctr_of() { ga_ctr_of "$1"; }   # app_ (BOSv1.6) or addon_ (BOSv1.5.x), see lib/test_helpers.sh
# "Up 3 minutes" / "Up About a minute" / "Up 2 hours" for a container name.
status_of() { docker ps --format '{{.Names}} {{.Status}}' 2>/dev/null | grep "^$1 " | head -1 | cut -d' ' -f2-; }

# ---------------------------------------------------------------------------
# Core's view, fetched ONCE through the ga_manager add-on (homeassistant_api:
# true, so it holds a SUPERVISOR_TOKEN). The single quotes are deliberate: the
# token must expand INSIDE the container, never on the host. Reduced to the
# three entity families this suite reads (room + valve climates, the valves'
# calibration numbers, the engine's sensor.hm_* decisions) so the file stays
# small on the 15 MB /tmp zram.
# ---------------------------------------------------------------------------
# fetch_states <outfile> — one /api/states read through gm, reduced to the three
# families. Returns non-zero (and leaves <outfile> empty) when gm is absent, the
# call fails or the answer is not a JSON list.
fetch_states() {
  : > "$1"
  [ -n "${GM:-}" ] || return 1
  docker exec "$GM" sh -c \
    'curl -fsS -m 20 -H "Authorization: Bearer $SUPERVISOR_TOKEN" http://supervisor/core/api/states' 2>/dev/null \
    | jq -c '[ .[] | select(.entity_id | startswith("climate.") or startswith("number.") or startswith("sensor.hm_")) ]' > "$1" 2>/dev/null \
    || { : > "$1"; return 1; }
  [ -s "$1" ]
}
# refresh_states - re-read Core's view into $STATES, keeping the old snapshot
# only when the new read succeeded. A decision is valid for 120 s
# (MIN_VALIDITY_S) and HEAT-02's broker tap alone holds the suite for 120 s, so
# a snapshot from the top of the run is already expired by HEAT-06 by
# construction (K31 BOSv1.5.1-rc1/rc3, 2026-10-13). Anything that judges a
# time-limited value must read it NOW.
refresh_states() {
  fetch_states "$STATES.new" || { rm -f "$STATES.new"; return 1; }
  mv "$STATES.new" "$STATES"
}
GM="$(ctr_of ga_manager)"
ga_require_addons HEAT ga_manager ga_mosquitto ga_influxdbv1   # missing = FAIL (the skips below only avoid a second report)
fetch_states "$STATES" || : > "$STATES"

# --- every room's mode, BEFORE anything below writes (Odoo #1195) ------------
# HEAT-09 writes a valve, which ga_heating rightly reads as a hand on the
# radiator: the room goes manual for 3 h. The snapshot is what HEAT-12 gives
# back at the end — each room its OWN previous mode, never a blanket `auto` —
# and the EXIT/INT/TERM trap gives it back too when the suite dies half-way.
# See room_modes.sh for why one restore right after the write was not enough.
. "$SCRIPT_DIR/room_modes.sh"
ROOM_SNAP="$TMP_DIR/ga-heat-room-modes.pre"
ROOM_SNAP_OK=0
rm -f "$ROOM_SNAP" "$ROOM_SNAP.done"
if [ -n "$GM" ] && hrm_snapshot "$ROOM_SNAP"; then ROOM_SNAP_OK=1; fi
heat_teardown() {
  [ "$ROOM_SNAP_OK" -eq 1 ] && [ ! -e "$ROOM_SNAP.done" ] || return 0
  : > "$ROOM_SNAP.done"
  echo "  heating teardown (suite ended early): giving every room its pre-suite mode back"
  hrm_restore "$ROOM_SNAP" | sed 's/^/        /'
  hrm_assert "$ROOM_SNAP" 2>&1 | sed 's/^/        -> /'
}
trap 'heat_teardown' EXIT
trap 'heat_teardown; exit 130' INT TERM

# --- the PAIRED valves, from zigbee2mqtt's own device table -----------------
# Core's registry only lists valves that already reached Core; this source
# says what was paired, whatever happened afterwards (lib: ga_paired_valves).
Z2M_DB="${GA_HEAT_Z2M_DB:-$HA_DIR/zigbee2mqtt/database.db}"
VALVES_KNOWN=0
PAIRED_VALVES=$(ga_paired_valves "$Z2M_DB" "$ENTITY_REG") && VALVES_KNOWN=1
NO_VALVE=0
[ "$VALVES_KNOWN" -eq 1 ] && [ -z "$PAIRED_VALVES" ] && NO_VALVE=1

# Every assertion below reads Core's state; without it the suite would be
# asserting on an empty file. FAIL, not SKIP: a device whose Core cannot be
# asked has no provable heating outcome, and hiding that is the failure mode
# this suite exists for (cf. ha_config_applied HCA-02).
H00_DESC="Core /api/states readable via ga_manager (jq present, non-empty climate/number/sensor.hm_ list)"
# An empty list is the expected answer on a device with no valve - and only
# there: Core must have ANSWERED ($STATES holds "[]", a failed read leaves it
# empty) and zigbee2mqtt must positively list no valve.
if [ "$NO_VALVE" -eq 1 ] && [ "$(jq 'length' "$STATES" 2>/dev/null)" = 0 ]; then
  skip_test "HEAT-00" "$H00_DESC" "no valve paired (zigbee2mqtt database.db lists no thermostat); Core answered with none"
else
  run_test_show "HEAT-00" "$H00_DESC" \
  'command -v jq >/dev/null || { echo "jq missing on host"; exit 1; }
   [ -n "$GM" ] || { echo "ga_manager container not running"; exit 1; }
   n=$(jq "length" "$STATES" 2>/dev/null || echo 0)
   [ "${n:-0}" -gt 0 ] || { echo "no climate/number/sensor.hm_ entity in Core (fetch failed or nothing paired)"; exit 1; }
   echo "$n climate/number/sensor.hm_ entities"'
fi

# --- the TRVs and their areas, from the REGISTRY (states carry no area) -----
# A zigbee2mqtt TRV is climate.0x<ieee> on the mqtt platform. Its area is the
# entity's own area_id, else its device's — the same resolution ga_heating uses
# (climate.py area_of). Output: "<area_id> <entity_id>" per TRV that HAS an area.
trv_areas() {
  [ -s "$ENTITY_REG" ] && [ -s "$DEVICE_REG" ] || return 0
  jq -r --slurpfile dev "$DEVICE_REG" '
    ($dev[0].data.devices | map({key: .id, value: .area_id}) | from_entries) as $darea
    | .data.entities[]
    | select(.entity_id | startswith("climate.0x"))
    | select(.platform == "mqtt")
    | (.area_id // $darea[.device_id // ""]) as $area
    | select($area != null)
    | "\($area) \(.entity_id)"' "$ENTITY_REG" 2>/dev/null
}
TRV_COUNT=$(trv_areas | wc -l | tr -d ' ')

# paired valves that have no room (no area in the registry, or no entity at all)
valves_without_room() {
  for _v in $PAIRED_VALVES; do
    [ -n "$(trv_areas | cut -d' ' -f2 | grep -xF "climate.$_v")" ] || echo "$_v"
  done
}
NO_TRV_REASON="no TRV paired"
[ "$TRV_COUNT" -eq 0 ] && [ -n "$PAIRED_VALVES" ] && NO_TRV_REASON="no paired TRV has a room — HEAT-01 FAILS"

# --- room entities: ga_heating platform, one per area ------------------------
# climate.py: unique_id = "ga_heating_<area_id>", has_entity_name = False, so
# the entity_id is the slug of the AREA NAME (climate.wohnzimmer), not the
# area_id. Resolve through the registry rather than guessing the slug.
room_entity_for_area() {
  jq -r --arg uid "ga_heating_$1" '
    .data.entities[] | select(.platform == "ga_heating" and .unique_id == $uid) | .entity_id' \
    "$ENTITY_REG" 2>/dev/null | head -1
}
# "<entity_id>" of every ga_heating room entity present in Core, with state.
room_entities() {
  jq -r '.[] | select(.entity_id | startswith("climate.")) | select(.entity_id | startswith("climate.0x") | not) | select(.attributes.valves != null) | .entity_id' "$STATES" 2>/dev/null
}
# area_id of a ga_heating room entity (the inverse of room_entity_for_area).
area_of_room() {
  jq -r --arg e "$1" '
    .data.entities[] | select(.platform == "ga_heating" and .entity_id == $e) | .unique_id | ltrimstr("ga_heating_")' \
    "$ENTITY_REG" 2>/dev/null | head -1
}
# room entities that own a DEDICATED sensor: room_sensor non-null (ga_heating
# >= 0.11), or - on an older component that has no room_sensor attribute - a
# temperature_source that is itself a sensor.*. NOT "anything but valve":
# temperature_source: house_average has no room sensor, so hmvapp publishes no
# decision for it and ga_heating never calibrates it (ADR-0021 section 3) - the
# suite must not demand one (K31 BOSv1.5.1-rc1/rc3: Kueche + Schlafzimmer).
rooms_with_sensor() {
  for _rws in $(room_entities); do
    _rsws=$(attr_of "$_rws" room_sensor)
    _srcws=$(attr_of "$_rws" temperature_source)
    if [ -n "$_rsws" ]; then echo "$_rws"
    else case "$_srcws" in sensor.*) echo "$_rws" ;; esac
    fi
  done
}
state_of()  { jq -r --arg e "$1" '.[] | select(.entity_id == $e) | .state' "$STATES" 2>/dev/null | head -1; }
attr_of()   { jq -r --arg e "$1" --arg a "$2" '.[] | select(.entity_id == $e) | .attributes[$a] // empty' "$STATES" 2>/dev/null | head -1; }
attr_json() { jq -c --arg e "$1" --arg a "$2" '.[] | select(.entity_id == $e) | .attributes[$a] // empty' "$STATES" 2>/dev/null | head -1; }

# =========================================================================
# HEAT-01 — a ga_heating room entity exists for every area with a TRV
# =========================================================================
# Red proof (K0, 2026-08-18, ga-heating fix/room-entity-area): the room entity
# existed and worked but sat in no area — every consumer that resolves "which
# room" through the registry saw nothing. This asserts the entity is there AND
# reachable in Core's state machine (state not unavailable), per area.
heat01() {
  _missing=""; _ok=0; _areas=0
  _lost=$(valves_without_room | tr '\n' ' ')
  if [ -n "$_lost" ]; then
    echo "paired valve(s) without a room (no area in Core's registry): $_lost"; return 1
  fi
  for _area in $(trv_areas | cut -d' ' -f1 | sort -u); do
    _areas=$((_areas+1))
    _room=$(room_entity_for_area "$_area")
    _st=""
    [ -n "$_room" ] && _st=$(state_of "$_room")
    case "$_st" in
      ""|unavailable|unknown) _missing="$_missing $_area(${_room:-no-entity}:${_st:-absent})" ;;
      *) _ok=$((_ok+1)) ;;
    esac
  done
  if [ -n "$_missing" ]; then
    echo "$_ok/$_areas areas have a live room entity; missing:$_missing"; return 1
  fi
  echo "$_ok/$_areas areas with a TRV have a live ga_heating room entity ($TRV_COUNT TRVs)"
}
if [ "$TRV_COUNT" -eq 0 ] && [ -z "$PAIRED_VALVES" ]; then
  skip_test "HEAT-01" "ga_heating room entity per area with a TRV" "no zigbee2mqtt TRV (climate.0x…) with an area in the entity registry"
else
  run_test_show "HEAT-01" "ga_heating room entity per area with a TRV (registry: platform ga_heating, unique_id ga_heating_<area>)" 'heat01'
fi

# =========================================================================
# HEAT-02 — one sender on the valves: <= 2 messages per valve on
#           zigbee2mqtt/<ieee>/set, counted ON THE BROKER for SET_TAP_S seconds
# =========================================================================
# Red proof: K31 rc22, 2026-09-03 — 22 per valve in 8 min from
# ga_hmvapp_addon 1.7.1 (a "state request" to /set every ~20 s), with
# ga_heating driving the same valves. At that rate a 120 s window holds ~6.
#
# WHY THE BROKER AND NOT THE z2m LOG (Odoo #1232). Until 2026-10 this counted
# `topic 'zigbee2mqtt/<ieee>/set'` lines in the z2m container log. Those are
# INFO lines; ga_zigbee2mqtt 2.12.1-8 (BOSv1.5.0-rc7) logs at warning — a
# deliberate SD-write decision that stays — so the grep read zero lines and the
# test PASSED with "0 messages" on K31 on 2026-10-11 without having looked at
# anything (rule 9). A /set message is an MQTT publish; the broker sees every
# one of them whatever any client logs. So the suite subscribes, as z2m's own
# MQTT user (the one client that must be able to read /set), for a fixed window.
#
# FAIL CLOSED: the tap must DELIVER something. It also subscribes to the
# retained zigbee2mqtt/bridge/state, which the broker hands over immediately on
# a working subscription — so "0 messages" means the tap is blind (credential,
# ACL, broker), never "no sender". No credential, no broker = FAIL, not SKIP:
# on a device with paired valves both must exist.
#
# The credential is read from z2m's configuration.yaml on the host into shell
# variables and handed to mosquitto_sub as a config FILE on stdin (never on a
# command line, so never in the process table), and is never printed.
Z2M_CFG="${GA_HEAT_Z2M_CFG:-$HA_DIR/zigbee2mqtt/configuration.yaml}"
SET_TAP_S="${GA_HEAT_SET_TAP_S:-120}"
SET_TAP="$TMP_DIR/ga-heat-set-tap.txt"
z2m_mqtt_cred() {
  [ -r "$Z2M_CFG" ] || return 1
  # the mqtt: block only; values may be quoted
  _mu=$(awk '/^mqtt:/{m=1;next} /^[^ #]/{m=0} m && $1=="user:"{sub(/^[^:]*:[ ]*/,"");gsub(/^["\047]|["\047]$/,"");print;exit}' "$Z2M_CFG")
  _mp=$(awk '/^mqtt:/{m=1;next} /^[^ #]/{m=0} m && $1=="password:"{sub(/^[^:]*:[ ]*/,"");gsub(/^["\047]|["\047]$/,"");print;exit}' "$Z2M_CFG")
  [ -n "$_mu" ] && [ -n "$_mp" ]
}
heat02() {
  _mq=$(ctr_of ga_mosquitto)
  [ -n "$_mq" ] || { echo "ga_mosquitto container absent — the /set traffic cannot be inspected"; return 1; }
  z2m_mqtt_cred || { echo "no z2m MQTT credential readable in $Z2M_CFG — the /set traffic cannot be inspected"; return 1; }
  # -W ends the subscription after SET_TAP_S (exit 27 = timeout, expected).
  printf -- '-u %s\n-P %s\n' "$_mu" "$_mp" \
    | docker exec -i "$_mq" sh -c 'umask 077; d=$(mktemp -d) || exit 1; cat > "$d/mosquitto_sub";
        XDG_CONFIG_HOME="$d" mosquitto_sub -h 127.0.0.1 -v -W "$1" \
          -t zigbee2mqtt/bridge/state -t "zigbee2mqtt/+" -t "zigbee2mqtt/+/set" 2>&1; rm -rf "$d"' \
        sh "$SET_TAP_S" > "$SET_TAP" 2>/dev/null || :
  unset _mu _mp
  _seen=$(grep -c '^zigbee2mqtt/' "$SET_TAP" 2>/dev/null); _seen=${_seen:-0}
  _states=$(grep -cE '^zigbee2mqtt/0x[0-9a-f]+ ' "$SET_TAP" 2>/dev/null); _states=${_states:-0}
  if [ "$_seen" -eq 0 ]; then
    echo "tap delivered 0 messages in ${SET_TAP_S}s — not even the retained bridge/state: nothing was inspected ($(head -c 120 "$SET_TAP" 2>/dev/null | tr '\n' ' '))"
    return 1
  fi
  grep -oE '^zigbee2mqtt/0x[0-9a-f]+/set ' "$SET_TAP" | sort | uniq -c > "$SET_COUNTS"
  _worst=0; _summary=""; _sets=0
  while read -r _n _topic; do
    _ieee=${_topic#zigbee2mqtt/}; _ieee=${_ieee%/set}
    _summary="$_summary $_ieee=$_n"; _sets=$((_sets+_n))
    [ "$_n" -gt "$_worst" ] && _worst=$_n
  done < "$SET_COUNTS"
  echo "broker tap ${SET_TAP_S}s: $_seen messages inspected ($_states device states), $_sets /set:${_summary:- none} (max $SET_MAX_PER_VALVE per valve)"
  [ "$_worst" -le "$SET_MAX_PER_VALVE" ]
}
H02_DESC="one sender per valve (<= $SET_MAX_PER_VALVE messages on zigbee2mqtt/<ieee>/set per valve, broker tap ${SET_TAP_S}s)"
if [ -z "$(ctr_of ga_zigbee2mqtt)" ]; then
  skip_test "HEAT-02" "$H02_DESC" "ga_zigbee2mqtt container absent — no valve traffic to inspect"
elif [ "$TRV_COUNT" -eq 0 ]; then
  skip_test "HEAT-02" "$H02_DESC" "$NO_TRV_REASON"
else
  run_test_show "HEAT-02" "$H02_DESC" 'heat02'
fi

# =========================================================================
# HEAT-03 — calibration is owned by ga_heating
# =========================================================================
# For every room whose temperature comes from a DEDICATED room sensor
# (attribute temperature_source != "valve"; climate.py exposes the sensor's
# entity_id there), the room entity must carry the calibration the component
# wrote: `calibration: {<valve>: {offset, written_at, source, reason}}` —
# ga_heating 0.4.0, shipped 2026-09-03, shape confirmed on K31. `source` is
# the decision provenance ("hmvapp" from the engine, "default" from the
# component's own fallback; null before the first write) — REQUIRED as a key,
# because without it nobody can tell whose offset sits on the valve, which is
# the ADR-0021 §3 question. Rooms on temperature_source: valve are never
# calibrated and are not inspected here.
# And the valve's own number.<ieee>_local_temperature_calibration must hold a
# value: `unknown` means nobody ever wrote an offset (measured on K0
# 2026-08-18: rooms reporting temperature_source: valve while a sensor existed).
# Missing attribute = FAIL "ga_heating < 0.4.0 — attribute absent": red on a
# device still carrying the older component, by design.
heat03() {
  _fail=""; _ok=0; _rooms=0
  for _room in $(rooms_with_sensor); do
    _rooms=$((_rooms+1)); _roomfail=0
    _cal=$(attr_json "$_room" calibration)
    if [ -z "$_cal" ] || [ "$_cal" = "null" ]; then
      _fail="$_fail $_room: ga_heating < 0.4.0 — calibration attribute absent;"; continue
    fi
    for _valve in $(attr_json "$_room" valves | jq -r '.[]?' 2>/dev/null); do
      _entry=$(printf '%s' "$_cal" | jq -c --arg v "$_valve" '.[$v] // empty' 2>/dev/null)
      if [ -z "$_entry" ] || ! printf '%s' "$_entry" | jq -e 'has("offset") and has("written_at") and has("source")' >/dev/null 2>&1; then
        _fail="$_fail $_room: no calibration{offset,written_at,source} for $_valve;"; _roomfail=1; continue
      fi
      _ieee=${_valve#climate.}
      _num=$(state_of "number.${_ieee}_local_temperature_calibration")
      case "$_num" in
        ""|unknown|unavailable) _fail="$_fail $_room: number.${_ieee}_local_temperature_calibration is ${_num:-absent};"; _roomfail=1 ;;
      esac
    done
    [ "$_roomfail" -eq 0 ] && _ok=$((_ok+1))
  done
  if [ -n "$_fail" ]; then echo "$_ok/$_rooms rooms with a dedicated sensor OK;$_fail"; return 1; fi
  echo "$_ok/$_rooms rooms with a dedicated sensor carry ga_heating calibration{offset,written_at,source} and a written valve offset"
}
ROOMS_WITH_SENSOR=$(rooms_with_sensor | wc -l | tr -d ' ')
if [ "$TRV_COUNT" -eq 0 ]; then
  skip_test "HEAT-03" "calibration owned by ga_heating (room attribute + valve offset written)" "$NO_TRV_REASON"
elif [ "$ROOMS_WITH_SENSOR" -eq 0 ]; then
  skip_test "HEAT-03" "calibration owned by ga_heating (room attribute + valve offset written)" "no room entity with a dedicated room sensor (temperature_source: valve everywhere)"
else
  run_test_show "HEAT-03" "calibration owned by ga_heating: calibration{offset,written_at,source} per valve on the room entity, number.<ieee>_local_temperature_calibration not unknown" 'heat03'
fi

# =========================================================================
# HEAT-04 — the room's mode reaches the state machine
# =========================================================================
# Red proof: 2026-08-27 (ga-heating #27) — climate.<room> showed `heat`, the
# store held nothing, the plan kept running. Store = HA Store("ga_heating"),
# file .storage/ga_heating, {"data": {"room_modes": {<entity_id>: <mode>}}}.
# The first room entity offering `auto` is compared: stored decision == live
# state. No store, or no decision for that room, = SKIP (nothing to compare
# — say so rather than pass).
heat04() {
  _room="$1"
  _live=$(state_of "$_room")
  _stored=$(jq -r --arg e "$_room" '.data.room_modes[$e] // empty' "$HEATING_STORE" 2>/dev/null)
  echo "$_room: live=$_live stored=${_stored:-<none>}"
  [ -n "$_stored" ] && [ "$_stored" = "$_live" ]
}
ROOM_AUTO=""
for _r in $(room_entities); do
  if attr_json "$_r" hvac_modes | jq -e 'index("auto") != null' >/dev/null 2>&1; then ROOM_AUTO="$_r"; break; fi
done
if [ "$TRV_COUNT" -eq 0 ]; then
  skip_test "HEAT-04" "room mode reaches the state machine (.storage/ga_heating room_modes == live state)" "$NO_TRV_REASON"
elif [ -z "$ROOM_AUTO" ]; then
  skip_test "HEAT-04" "room mode reaches the state machine (.storage/ga_heating room_modes == live state)" "no room entity with hvac_mode auto in Core"
elif [ ! -s "$HEATING_STORE" ]; then
  skip_test "HEAT-04" "room mode reaches the state machine (.storage/ga_heating room_modes == live state)" "$HEATING_STORE does not exist yet — no decision recorded"
elif [ -z "$(jq -r --arg e "$ROOM_AUTO" '.data.room_modes[$e] // empty' "$HEATING_STORE" 2>/dev/null)" ]; then
  skip_test "HEAT-04" "room mode reaches the state machine (.storage/ga_heating room_modes == live state)" "no decision recorded for $ROOM_AUTO in room_modes (live=$(state_of "$ROOM_AUTO"))"
else
  run_test_show "HEAT-04" "room mode reaches the state machine (.storage/ga_heating room_modes[$ROOM_AUTO] == live state)" "heat04 $ROOM_AUTO"
fi

# =========================================================================
# HEAT-05 — no add-on writes a PLAN SETPOINT or a MODE to a valve
# =========================================================================
# ADR-0021 amendment 2026-12-08 / ADR-0053 §13.11.1 (Thomas, option 1): ga_manager's
# profile_apply worker may write exactly ONE valve field, the TRVZB firmware frost
# floor `frost_protection_temperature`; ga_heating stays the only writer of everything
# else. This check polices both halves: red on a plan setpoint (or mode) from ANY of
# ga_hmvapp_addon, ga_default_addon, ga_manager; green on the frost floor alone.
#
# A WRITE LINE is one of two shapes, because the add-ons log their writes differently:
#   * hmvapp / default_addon: a publish to zigbee2mqtt/<ieee>/set on the log line (the
#     same keys also appear in every state echo, "Received message from
#     zigbee2mqtt/<ieee>: {...}", so the /set topic is the discriminator);
#   * ga_manager (0.284.0, profile_apply.py): the line
#       profile-apply: <valve friendly name> <- {<field>: <value>}
#     carried in the "msg" field of its JSON log line (LOG_FORMAT defaults to json).
#     ga_manager does NOT log the topic, so the /set discriminator alone is blind to
#     it — a check that only knew that shape would stay green on a ga_manager
#     setpoint write forever (rule 9: coverage, not exit code).
# A WRITE is a write line carrying occupied_heating_setpoint, current_heating_setpoint
# or system_mode. `frost_protection_temperature` is NOT matched: that one field IS the
# carve-out, from any add-on.
#
# `system_mode` stays red, from any add-on (Thomas' decision, 2026-12-10). ga_manager
# does not write it, so keeping it loses nothing, and the match is by field, so the
# frost-floor carve-out is not affected. Do not drop it to "simplify" the pattern.
#
# What was inspected is stated per add-on (lines, write lines, writes). Not silent:
#   * ga_hmvapp_addon / ga_default_addon absent = PASS saying so (ADR-0021 allows the
#     rework to remove hmvapp; default_addon is not on every device);
#   * ga_manager absent = FAIL: it is the one add-on the carve-out names, and the
#     suite reads Core through it, so a device without it is not a clean valve;
#   * a log `docker logs` cannot read = FAIL naming the add-on;
#   * nothing inspected at all = FAIL.
# A quiet window is normal (a profile apply is rare) and reported, not failed.
heat05() {
  _msg=""; _bad=0; _inspected=0
  _wl='zigbee2mqtt/0x[0-9a-f]+/set|profile-apply: .+ <- [{]'
  _wk='occupied_heating_setpoint|current_heating_setpoint|system_mode'
  for _slug in ga_hmvapp_addon ga_default_addon ga_manager; do
    _c=$(ctr_of "$_slug")
    if [ -z "$_c" ]; then
      if [ "$_slug" = ga_manager ]; then
        _msg="$_msg $_slug: container ABSENT, the add-on the frost-floor carve-out names cannot be inspected;"; _bad=1
      else
        _msg="$_msg $_slug: container absent, not inspected (allowed — ADR-0021 rework may remove it);"
      fi
      continue
    fi
    _log=$(docker logs --since "$SET_WINDOW" "$_c" 2>&1); _rc=$?
    if [ "$_rc" -ne 0 ]; then
      _msg="$_msg $_slug: log UNREADABLE (docker logs rc=$_rc), not inspected;"; _bad=1; continue
    fi
    _inspected=$((_inspected + 1))
    _lines=$(printf '%s\n' "$_log" | grep -c . )
    _sets=$(printf '%s\n' "$_log" | grep -cE "$_wl")
    _writes=$(printf '%s\n' "$_log" | grep -E "$_wl" | grep -cE "$_wk")
    _msg="$_msg $_slug: $_lines lines, $_sets write lines, $_writes setpoint/mode writes;"
    [ "$_writes" -eq 0 ] || _bad=1
  done
  [ "$_inspected" -gt 0 ] || { _msg="$_msg NOTHING inspected;"; _bad=1; }
  echo "last $SET_WINDOW:$_msg"
  [ "$_bad" -eq 0 ]
}
run_test_show "HEAT-05" "no add-on writes occupied_heating_setpoint/current_heating_setpoint/system_mode to a valve (hmvapp + default_addon + ga_manager logs, $SET_WINDOW; frost_protection_temperature is the ADR-0053 §13.11.1 carve-out)" 'heat05'

# =========================================================================
# HEAT-06 — a decision per valve (heating decision contract v1, ADR-0021 §3)
# =========================================================================
# The engine (ga_hmvapp_addon >= 2.0.0) publishes ONE HA sensor per valve via
# MQTT discovery: sensor.hm_<ieee>_desired_offset, state = desired offset,
# attributes contract (=1), reason, valid_until (ISO-8601 UTC), room,
# model_version, decided_at — only for valves in rooms WITH a dedicated
# sensor (a room on temperature_source: valve is never calibrated, so no
# decision is expected there). ga_heating 0.4.0 is the consumer; a missing,
# non-numeric, wrong-contract or EXPIRED decision means the valve runs on the
# component's fallback, which is exactly what the contract must make visible.
#
# valid_until is compared as a STRING: BusyBox date has no -d, so
# `date -u +%Y-%m-%dT%H:%M:%S` against the first 19 characters of the
# attribute is the whole comparison — correct only because the contract fixes
# the stamp to UTC (a "+02:00" stamp would compare two hours wrong).
#
# Too-young engine = SKIP, not FAIL: the first cycle needs the valves' first
# state echo; `docker ps` Status is the age source ("Up 3 minutes", "Up About
# a minute", "Up 2 hours") — no date arithmetic on the host.
engine_too_young() {
  case "$1" in
    Up\ Less*|Up\ *second*|Up\ About\ a\ minute*) return 0 ;;
    Up\ *minute*) _m=$(printf '%s' "$1" | cut -d' ' -f2); [ "${_m:-0}" -lt "$ENGINE_MIN_UP_MIN" ] 2>/dev/null && return 0 ;;
  esac
  return 1
}
heat06() {
  refresh_states || { echo "could not re-read Core's states right before the check - a stale snapshot would expire every 120 s decision"; return 1; }
  _now=$(date -u +%Y-%m-%dT%H:%M:%S)
  _fail=""; _ok=0; _n=0
  for _room in $(rooms_with_sensor); do
    for _valve in $(attr_json "$_room" valves | jq -r '.[]?' 2>/dev/null); do
      _n=$((_n+1))
      _ieee=${_valve#climate.}
      _sensor="sensor.hm_${_ieee}_desired_offset"
      _st=$(state_of "$_sensor")
      if [ -z "$_st" ]; then _fail="$_fail $_room/$_ieee: $_sensor absent;"; continue; fi
      if ! jq -en --arg s "$_st" '($s | tonumber) | type == "number"' >/dev/null 2>&1; then
        _fail="$_fail $_room/$_ieee: state '$_st' not numeric;"; continue
      fi
      _contract=$(attr_of "$_sensor" contract)
      if ! jq -en --arg c "$_contract" '($c | tonumber) == 1' >/dev/null 2>&1; then
        _fail="$_fail $_room/$_ieee: contract=${_contract:-absent} (want 1);"; continue
      fi
      _vu=$(attr_of "$_sensor" valid_until | cut -c1-19)
      if [ -z "$_vu" ] || ! jq -en --arg a "$_vu" --arg b "$_now" '$a > $b' >/dev/null 2>&1; then
        _fail="$_fail $_room/$_ieee: valid_until=${_vu:-absent} <= now=${_now}Z;"; continue
      fi
      _ok=$((_ok+1))
    done
  done
  [ "$_n" -gt 0 ] || { echo "0 valves in rooms with a dedicated sensor — nothing inspected"; return 1; }
  if [ -n "$_fail" ]; then echo "$_ok/$_n valves hold a valid contract-1 decision;$_fail"; return 1; fi
  echo "$_ok/$_n valves hold sensor.hm_<ieee>_desired_offset: numeric, contract=1, valid_until > ${_now}Z"
}
ENGINE=$(ctr_of "$ENGINE_SLUG")
ENGINE_STATUS=""
[ -n "$ENGINE" ] && ENGINE_STATUS=$(status_of "$ENGINE")
H06_DESC="a valid decision per valve (sensor.hm_<ieee>_desired_offset numeric, contract=1, valid_until in the future; rooms with a dedicated sensor)"
if [ "$TRV_COUNT" -eq 0 ]; then
  skip_test "HEAT-06" "$H06_DESC" "$NO_TRV_REASON"
elif [ "$ROOMS_WITH_SENSOR" -eq 0 ]; then
  skip_test "HEAT-06" "$H06_DESC" "no room entity with a dedicated room sensor (temperature_source: valve everywhere)"
elif [ -z "$ENGINE" ]; then
  skip_test "HEAT-06" "$H06_DESC" "decision engine not installed — HEAT-06 needs $ENGINE_SLUG >= 2.0.0"
elif engine_too_young "$ENGINE_STATUS"; then
  skip_test "HEAT-06" "$H06_DESC" "engine up < $ENGINE_MIN_UP_MIN min ($ENGINE_STATUS) — first decision cycle not guaranteed yet"
else
  run_test_show "HEAT-06" "$H06_DESC" 'heat06'
fi

# =========================================================================
# HEAT-07 — engine liveness: one gd_data.hm_liveness row per room per cycle
# =========================================================================
# The engine writes one row per room per 60 s cycle into the LOCAL InfluxDB
# 1.x (add-on ga_influxdbv1, host :8086): measurement hm_liveness, tag
# room (= area id), fields reason (string), decided (0/1). NOT system_info —
# that measurement belongs to the model. A row younger than 5 min per room
# with a dedicated sensor is the outcome; a published decision with no
# liveness row is a stale retained MQTT message, which HEAT-06 alone cannot
# tell from a live engine.
#
# Credential path (same as addons_running ADR-17): the engine's OWN delivered
# credential, read from its host-side options.json into shell variables and
# handed to curl via --data-urlencode — never echoed, never printed; every
# message below is built from the response, not the request.
influx_cred() {
  _opt=""
  for _o in "$ADDON_DATA"/*_"$ENGINE_SLUG"/options.json; do
    [ -e "$_o" ] && { _opt="$_o"; break; }
  done
  [ -n "$_opt" ] || return 1
  _iu=$(sed -n 's/.*"INFLUXDB_USERNAME"[^"]*"\([^"]*\)".*/\1/p' "$_opt" | head -1)
  _ip=$(sed -n 's/.*"INFLUXDB_PASSWORD"[^"]*"\([^"]*\)".*/\1/p' "$_opt" | head -1)
  [ -n "$_iu" ] && [ -n "$_ip" ]
}
heat07() {
  _fail=""; _ok=0; _n=0
  influx_cred || { echo "credential unreadable at query time"; return 1; }
  for _room in $(rooms_with_sensor); do
    _n=$((_n+1))
    _area=$(area_of_room "$_room")
    if [ -z "$_area" ]; then _fail="$_fail $_room: no ga_heating registry entry — area id unknown;"; continue; fi
    _body=$(curl -s -m 15 -G "$INFLUX_URL/query" \
              --data-urlencode "u=$_iu" --data-urlencode "p=$_ip" \
              --data-urlencode "db=$INFLUX_DB" \
              --data-urlencode "q=SELECT LAST(\"decided\") FROM \"hm_liveness\" WHERE \"room\"='$_area' AND time > now() - $LIVENESS_WINDOW" 2>/dev/null)
    case "$_body" in
      '')                      _fail="$_fail $_area: no response from $INFLUX_URL;" ;;
      *'"error"'*)             _fail="$_fail $_area: influx refused: $(printf '%s' "$_body" | cut -c1-120);" ;;
      *'"series"'*'"values"'*) _ok=$((_ok+1)) ;;
      *)                       _fail="$_fail $_area: no hm_liveness row within $LIVENESS_WINDOW;" ;;
    esac
  done
  unset _iu _ip
  [ "$_n" -gt 0 ] || { echo "0 rooms with a dedicated sensor — nothing inspected"; return 1; }
  if [ -n "$_fail" ]; then echo "$_ok/$_n rooms have a fresh hm_liveness row;$_fail"; return 1; fi
  echo "$_ok/$_n rooms with a dedicated sensor have a gd_data.hm_liveness row younger than $LIVENESS_WINDOW"
}
H07_DESC="engine liveness: gd_data.hm_liveness row per room (tag room=<area_id>) younger than $LIVENESS_WINDOW, under the engine's own credential"
if [ "$TRV_COUNT" -eq 0 ]; then
  skip_test "HEAT-07" "$H07_DESC" "$NO_TRV_REASON"
elif [ "$ROOMS_WITH_SENSOR" -eq 0 ]; then
  skip_test "HEAT-07" "$H07_DESC" "no room entity with a dedicated room sensor (temperature_source: valve everywhere)"
elif [ -z "$ENGINE" ]; then
  skip_test "HEAT-07" "$H07_DESC" "decision engine not installed — HEAT-07 needs $ENGINE_SLUG >= 2.0.0"
elif [ -z "$(ctr_of ga_influxdbv1)" ]; then
  skip_test "HEAT-07" "$H07_DESC" "ga_influxdbv1 absent (HEAT-REQ-ga_influxdbv1 FAILS)"
elif ! command -v curl >/dev/null 2>&1; then
  skip_test "HEAT-07" "$H07_DESC" "no credential path for local InfluxDB from the host (curl absent)"
elif ! influx_cred; then
  skip_test "HEAT-07" "$H07_DESC" "no credential path for local InfluxDB from the host ($ENGINE_SLUG options.json without INFLUXDB_USERNAME/INFLUXDB_PASSWORD)"
else
  run_test_show "HEAT-07" "$H07_DESC" 'heat07'
fi

# =========================================================================
# HEAT-08 — one long-lived MQTT client
# =========================================================================
# The engine holds exactly ONE MQTT client (id ga_hmvapp_decisions) and
# reconnects only when the broker restarts. Mosquitto logs every connect as
# "New client connected from <ip>:<port> as <clientid> (...)". Two counts over
# the last 10 minutes, each allowed <= 10:
#   * connects whose client id starts with ga_hmvapp — the contract's own id;
#   * connects from the engine container's address — because hmvapp 1.7.1
#     opened a fresh client for EVERY read and write (several per valve per
#     3-second cycle, K31 rc22, 2026-09-03) under paho's random ids, which the
#     prefix alone would never see. The address is read from docker inspect
#     and used only as a grep key; the message carries counts, never the address.
# The total connect count is reported for coverage (rule 9).
heat08() {
  _mq=$(ctr_of ga_mosquitto)
  _log=$(docker logs --since "$SET_WINDOW" "$_mq" 2>&1 | grep "New client connected")
  _total=$(printf '%s\n' "$_log" | grep -c "New client connected")
  _byid=$(printf '%s\n' "$_log" | sed -n 's/.*New client connected from [^ ]* as \([^ ]*\).*/\1/p' | grep -c "^$ENGINE_CLIENT_PREFIX")
  _eip=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$ENGINE" 2>/dev/null | head -1)
  _byip="n/a"
  [ -n "$_eip" ] && _byip=$(printf '%s\n' "$_log" | grep -c "connected from $_eip:")
  echo "last $SET_WINDOW: $_total client connects total, $_byid with client id ${ENGINE_CLIENT_PREFIX}*, $_byip from the engine's address (max $MQTT_CONNECT_MAX each)"
  [ "$_byid" -le "$MQTT_CONNECT_MAX" ] || return 1
  [ "$_byip" = "n/a" ] || [ "$_byip" -le "$MQTT_CONNECT_MAX" ]
}
H08_DESC="one long-lived MQTT client: <= $MQTT_CONNECT_MAX connects as ${ENGINE_CLIENT_PREFIX}* (and from the engine's address) in the mosquitto log, $SET_WINDOW"
if [ -z "$(ctr_of ga_mosquitto)" ]; then
  skip_test "HEAT-08" "$H08_DESC" "ga_mosquitto absent — no broker log (HEAT-REQ-ga_mosquitto FAILS)"
elif [ -z "$ENGINE" ]; then
  skip_test "HEAT-08" "$H08_DESC" "decision engine not installed — HEAT-08 needs $ENGINE_SLUG >= 2.0.0"
else
  run_test_show "HEAT-08" "$H08_DESC" 'heat08'
fi

# ---------------------------------------------------------------------------
# HEAT-09 — the valves still ACCEPT a command.
#
# THE DEFECT THIS EXISTS FOR, measured on K31 on 2026-09-16. After restoring a
# Zigbee network onto a reflashed device, every valve went on REPORTING — full
# payloads, every few seconds, five of five — and stopped ACCEPTING anything.
# `climate.set_temperature` answered 200 and changed nothing, for three minutes,
# in every mode. The cause was the coordinator's outgoing frame counter: the
# restore put it back to the value the devices had already seen, so each command
# looked like a replay and was dropped.
#
# Nothing in this suite could see that. Every other check reads what the device
# SAYS, and saying was exactly the half that still worked. A whole afternoon went
# into re-measuring product behaviour on a flat whose radios were one-way.
#
# So this asks for an OUTCOME in the only direction the others do not: write a
# setpoint, read it back. It restores the previous value afterwards — a test that
# leaves a resident's heating turned up is a defect of its own.
#
# Deliberately ONE valve: the failure is a property of the coordinator, not of a
# device, so six writes would prove the same thing six times and take six times
# as long on a sleepy end device.
# ---------------------------------------------------------------------------
H09_DESC="a valve ACCEPTS a setpoint (write, read back, restore) — the direction reporting cannot prove"

heat09() {
  [ -n "$GM" ] || { echo "ga_manager container not running"; exit 1; }
  v=$(jq -r '[ .[] | select(.entity_id | startswith("climate.0x"))
               | select(.attributes.temperature != null)
               | .entity_id ] | first // empty' "$STATES" 2>/dev/null)
  [ -n "$v" ] || { echo "no valve with a setpoint in Core — the skip guard above should have caught this"; exit 1; }

  before=$(jq -r --arg v "$v" '[ .[] | select(.entity_id == $v) | .attributes.temperature ] | first' "$STATES")
  case "$before" in ''|null) echo "could not read the current setpoint of $v"; exit 1;; esac

  # A step the valve can represent, and away from any limit.
  want=$(awk -v b="$before" 'BEGIN { t = b + 0.5; if (t > 29) t = b - 0.5; printf "%.1f", t }')

  call() {
    docker exec "$GM" sh -c \
      "curl -fsS -m 20 -X POST -H \"Authorization: Bearer \$SUPERVISOR_TOKEN\" \
            -H 'Content-Type: application/json' \
            -d '{\"entity_id\":\"$v\",\"temperature\":$1}' \
            http://supervisor/core/api/services/climate/set_temperature" >/dev/null 2>&1
  }
  read_back() {
    docker exec "$GM" sh -c \
      'curl -fsS -m 20 -H "Authorization: Bearer $SUPERVISOR_TOKEN" http://supervisor/core/api/states/'"$v" 2>/dev/null \
      | jq -r '.attributes.temperature // empty'
  }

  # ga-heating >= 0.11: a write straight to a valve is what a resident's hand on the
  # device looks like, so the room goes manual for its cap (3 h). The ROOM's mode is
  # not given back here: one restore right after this write lost to the valve's late
  # report (two rooms on `heat` for 3 h on a canary, 2026-10-08). HEAT-12 does it for
  # every room, re-checked after a settle period, from the snapshot taken above.

  call "$want" || { echo "the service call itself failed for $v"; exit 1; }

  # A battery valve answers in seconds when the path is healthy; it answered in
  # ten on the day this was written. Sixty is generous and still bounded.
  # Overridable so the suite's own selftest does not sit through a minute per
  # fixture. On a device the defaults apply; nothing shortens the real wait.
  step="${GA_HEAT_SETPOINT_STEP_S:-5}"
  tries="${GA_HEAT_SETPOINT_TRIES:-12}"
  got=""
  i=0
  while [ "$i" -lt "$tries" ]; do
    sleep "$step"; i=$((i+1))
    got=$(read_back)
    [ "$got" = "$want" ] && break
  done

  # Put it back whatever the outcome, and do not let the restore mask a failure.
  call "$before" >/dev/null 2>&1 || :

  if [ "$got" != "$want" ]; then
    echo "$v did not accept the setpoint: asked for $want, still reads ${got:-<unreadable>} after $((tries*step))s."
    echo "The valve may still be REPORTING normally — that is the trap. Check the"
    echo "coordinator's outgoing frame counter (a restored Zigbee network resets it"
    echo "to a value the devices have already seen, and every command is then"
    echo "dropped as a replay): zigbee-roster-preserve.sh restore --bump-counter."
    exit 1
  fi
  echo "$v accepted $want within $((i*step))s and was restored to $before (its room: HEAT-12)"
}

# A valve with no setpoint at all is a device nothing has been asked of yet —
# "nothing to write to" is not "the radio is dead", and failing on it would make
# this red on every unpaired bench device until somebody switched it off.
if [ "$(jq '[ .[] | select(.entity_id | startswith("climate.0x"))
              | select(.attributes.temperature != null) ] | length' "$STATES" 2>/dev/null || echo 0)" -eq 0 ]; then
  skip_test "HEAT-09" "$H09_DESC" "no zigbee2mqtt valve with a setpoint on this device — nothing to write to"
else
  run_test_show "HEAT-09" "$H09_DESC" 'heat09'
fi

# ---------------------------------------------------------------------------
# HEAT-10/11 — an override a resident cannot see
#
# ga_heating's own source says it: "a bounded override nobody can see is
# indistinguishable from an unbounded one". From 0.10.0 a room publishes what is
# overriding it, and ga_manager 0.200.0 watches that the override is actually
# carried out. Both halves are asserted HERE, at the seam, because the unit tests
# on either side pass whether or not the two ever meet:
#
#   HEAT-10  the producer  — every room entity publishes an `override` attribute
#   HEAT-11  the consumer  — ga.heating_override reports, and is not `unknown`
#
# HEAT-11 is the half that catches the real regression. `unknown` is what the
# check returns when no room carries the attribute, i.e. when a device ships a
# ga_heating older than the pin claims — the "declared is not served" shape this
# project paid for four times on 2026-09-23 alone.
# ---------------------------------------------------------------------------
H10_DESC="every room thermostat publishes its override state (ga_heating >= 0.10.0)"
GA_ROOMS=$(jq -r '[ .[] | select(.entity_id | startswith("climate."))
                    | select(.attributes.valves != null) ] | length' "$STATES" 2>/dev/null || echo 0)
if [ "${GA_ROOMS:-0}" -eq 0 ]; then
  skip_test "HEAT-10" "$H10_DESC" "no room thermostat on this device — nothing to override"
else
  run_test_show "HEAT-10" "$H10_DESC" \
    '_n=$(jq -r "[ .[] | select(.entity_id | startswith(\"climate.\"))
                    | select(.attributes.valves != null)
                    | select(.attributes | has(\"override\")) ] | length" "'"$STATES"'");
     _t='"$GA_ROOMS"';
     [ "$_n" = "$_t" ] || { echo "only $_n of $_t room(s) publish an override attribute — ga_heating predates 0.10.0"; exit 1; }
     echo "$_n/$_t rooms publish their override state"'
fi

H11_DESC="ga.heating_override reports a verdict (never 'unknown', which means the attribute never arrived)"
if [ -z "$GM" ]; then
  skip_test "HEAT-11" "$H11_DESC" "ga_manager container absent — no health engine to ask"
elif [ "${GA_ROOMS:-0}" -eq 0 ]; then
  skip_test "HEAT-11" "$H11_DESC" "no room thermostat on this device"
else
  run_test_show "HEAT-11" "$H11_DESC" \
    '_tok=$(docker exec '"$GM"' cat /data/auth.token 2>/dev/null);
     [ -n "$_tok" ] || { echo "no ga_manager API token at /data/auth.token — cannot ask the health engine"; exit 1; }
     _j=$(docker exec '"$GM"' curl -fsS -m 20 -H "Authorization: Bearer $_tok" http://127.0.0.1:8099/health 2>/dev/null);
     [ -n "$_j" ] || { echo "ga_manager health endpoint returned nothing (with a valid token)"; exit 1; }
     _s=$(printf "%s" "$_j" | jq -r ".checks[]? | select(.name==\"ga.heating_override\") | .state" 2>/dev/null | head -1);
     [ -n "$_s" ] || { echo "ga.heating_override is not in the health report — ga_manager predates 0.200.0"; exit 1; }
     [ "$_s" != "unknown" ] || { echo "ga.heating_override is unknown: no room carries the attribute, so nothing can be concluded"; exit 1; }
     _v=$(printf "%s" "$_j" | jq -r ".checks[]? | select(.name==\"ga.heating_override\") | .value" 2>/dev/null | head -1);
     echo "state=$_s value=$_v"'
fi

# ---------------------------------------------------------------------------
# HEAT-12 — every room is given back the mode it had before this suite (Odoo #1195)
#
# Measured on a staging canary, 2026-10-08: after the device suite two rooms stood
# on `heat` (manual) for 3 h, and ga.heating_plan fell from 3/3 to 1/3 rooms until
# the cap ran out. A suite that leaves a resident's room on manual is a defect of
# its own, and an unasserted restore is a hope: this restores through ga_heating's
# own service (climate.set_hvac_mode on the room), waits, re-reads Core, repeats
# until a round needs no write, and then asserts on Core afresh — naming every
# room that is not back. Its own mode, never a blanket `auto`: a room a resident
# had put on manual before the suite stays manual.
# ---------------------------------------------------------------------------
H12_DESC="every room is back in its pre-suite mode (snapshot -> climate.set_hvac_mode -> re-read after ${HRM_SETTLE_S}s)"
if [ -z "$GM" ]; then
  skip_test "HEAT-12" "$H12_DESC" "ga_manager container absent — this suite wrote nothing"
elif [ "$ROOM_SNAP_OK" -ne 1 ]; then
  : > "$ROOM_SNAP.done"
  show_verdict "HEAT-12" "$H12_DESC" 1 "no snapshot of the room modes was taken (Core unreadable at suite start) — nothing proves the rooms were given back"
elif [ ! -s "$ROOM_SNAP" ]; then
  : > "$ROOM_SNAP.done"
  skip_test "HEAT-12" "$H12_DESC" "no room thermostat on this device"
else
  : > "$ROOM_SNAP.done"
  run_test_show "HEAT-12" "$H12_DESC" 'hrm_restore "$ROOM_SNAP"; hrm_assert "$ROOM_SNAP"'
fi

ROOM_SNAP_OK=0   # given back (or nothing to give): the EXIT trap has nothing left to do
rm -f "$STATES" "$SET_COUNTS" "$SET_TAP" "$ROOM_SNAP" "$ROOM_SNAP.done"
suite_end
