#!/usr/bin/env bash
# selftest.sh — prove the heating suite can go BOTH red and green, without a device.
#
# Runs tests/ga_tests/heating/test.sh — the LIVE definition, not a copy — over
# fixture trees whose verdict is known in advance. docker and curl are replaced
# by shims (fixtures/shim/) that answer from the fixture; the registries, the
# ga_heating store and the add-on options.json are read by the suite itself
# through GA_HEAT_HA_DIR / GA_HEAT_ADDON_DATA. Same reasoning as
# tests/ga_tests/provisioning/selftest.sh: a paste of failing output is
# evidence once, about one version; this is evidence on every run.
#
# must-pass is not padding: a suite that flags every device gets ignored, which
# is a slower way of having no suite at all — so the finished device is
# asserted green as hard as the broken ones are asserted red.
#
# Fixtures (tests/ga_tests/heating/fixtures/): base/ is the finished device
# (ga_heating 0.4.0 + engine 2.0.0, contract v1); every other directory holds
# ONLY the files that differ from base/ — the shims fall back to base/ per file.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SUITE="$HERE/test.sh"
FIXTURES="$HERE/fixtures"
export GA_HEAT_FIXTURE_BASE="$FIXTURES/base"
export GA_HEAT_TMP
GA_HEAT_TMP="$(mktemp -d)"
trap 'rm -rf "$GA_HEAT_TMP"' EXIT
fails=0
ran=0

[[ -x "$SUITE" ]] || { echo "FATAL: $SUITE missing or not executable"; exit 1; }
[[ -d "$FIXTURES/base" ]] || { echo "FATAL: $FIXTURES/base missing"; exit 1; }
for tool in jq sed grep; do command -v "$tool" >/dev/null || { echo "FATAL: $tool missing"; exit 1; }; done

# run <fixture> → suite output (cached per fixture; the suite is one process)
declare -A OUT
run() {
  local fx="$1"
  [[ -n "${OUT[$fx]:-}" ]] && return 0
  [[ -d "$FIXTURES/$fx" ]] || { echo "FATAL: fixture $fx missing"; exit 1; }
  local addon_data="$FIXTURES/base/addons-data"
  [[ -d "$FIXTURES/$fx/addons-data" ]] && addon_data="$FIXTURES/$fx/addons-data"
  : > "$GA_HEAT_TMP/curl-args.log"
  rm -f "$GA_HEAT_TMP/tapped"   # the shim's clock: set when HEAT-02's broker tap has run
  # HEAT-09 polls a valve for up to a minute on a real device. In here the
  # answer is a file and never changes, so one short try is the whole truth —
  # waiting longer would only make the selftest slower, not more honest.
  # A fixture with a `fake-ha` marker gets a STATEFUL Core (the shim's
  # GA_HEAT_LIVE file): service calls change what the next read returns, so the
  # room-mode teardown is judged on where the rooms END, not on what was sent.
  # HEAT-02 reads z2m's MQTT credential from configuration.yaml; a fixture may
  # carry its own (must-fail-set-no-cred), else base/'s.
  local z2m_cfg="$FIXTURES/base/ha/zigbee2mqtt/configuration.yaml"
  [[ -e "$FIXTURES/$fx/ha/zigbee2mqtt/configuration.yaml" ]] && z2m_cfg="$FIXTURES/$fx/ha/zigbee2mqtt/configuration.yaml"
  # A fixture with its own registries / device table brings ha/.storage and/or
  # ha/zigbee2mqtt/database.db; else base/'s.
  local ha_dir="$FIXTURES/base/ha" z2m_db="$FIXTURES/base/ha/zigbee2mqtt/database.db"
  [[ -d "$FIXTURES/$fx/ha/.storage" ]] && ha_dir="$FIXTURES/$fx/ha"
  [[ -e "$FIXTURES/$fx/ha/zigbee2mqtt/database.db" ]] && z2m_db="$FIXTURES/$fx/ha/zigbee2mqtt/database.db"
  local live=""
  [[ -e "$FIXTURES/$fx/fake-ha" ]] && { live="$GA_HEAT_TMP/live.$fx.json"; rm -f "$live" "$live".*; }
  OUT[$fx]="$(PATH="$FIXTURES/shim:$PATH" GA_HEAT_FIXTURE="$FIXTURES/$fx" \
              GA_HEAT_HA_DIR="$ha_dir" GA_HEAT_Z2M_DB="$z2m_db" GA_HEAT_ADDON_DATA="$addon_data" \
              GA_HEAT_Z2M_CFG="$z2m_cfg" \
              GA_HEAT_SETPOINT_STEP_S=0 GA_HEAT_SETPOINT_TRIES=1 \
              GA_HEAT_RESTORE_SETTLE_S=0 GA_HEAT_LIVE="$live" \
              sh "${SUITE_OVERRIDE:-$SUITE}" 2>&1)"
  cp "$GA_HEAT_TMP/curl-args.log" "$GA_HEAT_TMP/curl-args.$fx.log"
}

# verdict <fixture> <HEAT-id> → PASS|FAIL|SKIP|absent
verdict() {
  run "$1"
  local v
  v="$(printf '%s\n' "${OUT[$1]}" | awk -v id="$2:" '$2==id {print $1; exit}')"
  echo "${v:-absent}"
}

expect() {
  local fixture="$1" id="$2" want="$3" got
  run "$fixture"   # in THIS shell: verdict runs in a subshell, and a run cached there is lost
  got="$(verdict "$fixture" "$id")"
  ran=$((ran + 1))
  if [[ "$got" == "$want" ]]; then
    echo "  ok    $fixture/$id → $got"
  else
    echo "  FAIL  $fixture/$id → $got (expected $want)"
    printf '%s\n' "${OUT[$fixture]}" | grep -E "^ *(PASS|FAIL|SKIP) +$id:|-> " | sed 's/^/          | /'
    fails=$((fails + 1))
  fi
}
# expect_detail <fixture> <substring> — the FAIL/SKIP line must SAY WHY
expect_detail() {
  local fixture="$1" want="$2"
  run "$fixture"
  ran=$((ran + 1))
  if grep <<<"${OUT[$fixture]}" -qF -- "$want"; then
    echo "  ok    $fixture says: $want"
  else
    echo "  FAIL  $fixture does not say: $want"
    printf '%s\n' "${OUT[$fixture]}" | sed 's/^/          | /'
    fails=$((fails + 1))
  fi
}

echo "== base (finished device: ga_heating 0.4.0, engine 2.0.0 — must NOT be flagged) =="
for id in HEAT-00 HEAT-01 HEAT-02 HEAT-03 HEAT-04 HEAT-05 HEAT-06 HEAT-07 HEAT-08; do
  expect base "$id" PASS
done
# HEAT-07 asked for the room WITH a sensor and NOT for the valve-only room:
run base
ran=$((ran + 1))
if grep -qF "\"room\"='wohnzimmer'" "$GA_HEAT_TMP/curl-args.base.log" && ! grep -qF "'bad'" "$GA_HEAT_TMP/curl-args.base.log"; then
  echo "  ok    base/HEAT-07 queried room=wohnzimmer only (the valve-only room 'bad' was not asked)"
else
  echo "  FAIL  base/HEAT-07 query scope wrong:"; sed 's/^/          | /' "$GA_HEAT_TMP/curl-args.base.log"; fails=$((fails + 1))
fi

# HEAT-02 — one sender per valve, counted on the BROKER (Odoo #1232). The z2m
# container log in every fixture here is EMPTY — exactly what z2m 2.12.1-8 at
# warning level leaves behind — so each verdict below is proof that HEAT-02 no
# longer depends on z2m's log level. The old log grep PASSED all four.
expect_detail base "6 messages inspected (4 device states), 1 /set: 0x0cae5ffffeab11e6=1"
echo "== must-fail-set-double-sender (two senders: 6 /set on one valve in the window) =="
expect must-fail-set-double-sender HEAT-02 FAIL
expect_detail must-fail-set-double-sender "0x0cae5ffffeab11e7=6"
echo "== must-fail-set-tap-blind (broker refuses the tap: 0 messages = nothing inspected) =="
expect must-fail-set-tap-blind HEAT-02 FAIL
expect_detail must-fail-set-tap-blind "tap delivered 0 messages"
echo "== must-fail-set-no-cred (no z2m MQTT credential: cannot inspect = FAIL, not PASS) =="
expect must-fail-set-no-cred HEAT-02 FAIL
expect_detail must-fail-set-no-cred "no z2m MQTT credential readable"

# HEAT-05 — the only thing an add-on may write to a radiator valve is the TRVZB
# firmware frost floor (ADR-0021 amendment 2026-12-08, ADR-0053 §13.11.1: ga_manager's
# profile_apply writes `frost_protection_temperature`; ga_heating is the only writer of
# everything else). The ga_manager fixtures carry the EXACT log shape ga_manager 0.284.0
# emits (JSON "msg": "profile-apply: <valve> <- {<field>: <value>}", generated with its
# real _JsonFormatter) — NOT a zigbee2mqtt/<ieee>/set topic, which it never logs. Each
# asserts the coverage line too: "0 writes" over 0 write lines proves nothing (rule 9).
echo "== HEAT-05 must-pass-manager-frost-floor (ga_manager writes ONLY frost_protection_temperature: the carve-out) =="
expect must-pass-manager-frost-floor HEAT-05 PASS
expect_detail must-pass-manager-frost-floor "ga_manager: 3 lines, 2 write lines, 0 setpoint/mode writes;"
echo "== HEAT-05 must-pass-manager-state-echo (setpoint keys in a state echo are not a write) =="
expect must-pass-manager-state-echo HEAT-05 PASS
expect_detail must-pass-manager-state-echo "ga_manager: 2 lines, 1 write lines, 0 setpoint/mode writes;"
echo "== HEAT-05 must-fail-manager-setpoint / current / spaced name / mixed dict (plan setpoint from ga_manager is RED) =="
expect must-fail-manager-setpoint HEAT-05 FAIL
expect_detail must-fail-manager-setpoint "ga_manager: 2 lines, 1 write lines, 1 setpoint/mode writes;"
expect must-fail-manager-current-setpoint HEAT-05 FAIL
expect must-fail-manager-setpoint-spaced-name HEAT-05 FAIL
expect must-fail-manager-frost-and-setpoint HEAT-05 FAIL
echo "== HEAT-05 must-fail-manager-system-mode (system_mode stays policed: ga_manager does not write it) =="
expect must-fail-manager-system-mode HEAT-05 FAIL
echo "== HEAT-05 must-fail-hmvapp-setpoint / must-fail-default-system-mode (the original add-on cases stay red) =="
expect must-fail-hmvapp-setpoint HEAT-05 FAIL
expect_detail must-fail-hmvapp-setpoint "ga_hmvapp_addon: 1 lines, 1 write lines, 1 setpoint/mode writes;"
expect must-fail-default-system-mode HEAT-05 FAIL
echo "== HEAT-05 must-fail-manager-absent / must-fail-log-unreadable (cannot inspect = RED, not green) =="
expect must-fail-manager-absent HEAT-05 FAIL
expect_detail must-fail-manager-absent "ga_manager: container ABSENT"
expect must-fail-log-unreadable HEAT-05 FAIL
expect_detail must-fail-log-unreadable "ga_manager: log UNREADABLE"

echo "== must-fail-calibration-no-source (ga_heating < 0.4.0 shape: entry without source) =="
expect must-fail-calibration-no-source HEAT-03 FAIL
expect_detail must-fail-calibration-no-source "no calibration{offset,written_at,source} for climate.0x0cae5ffffeab11e6"
expect must-fail-calibration-no-source HEAT-06 PASS   # the decision side is fine here

echo "== must-fail-decision-expired (valid_until in the past) =="
expect must-fail-decision-expired HEAT-06 FAIL
expect_detail must-fail-decision-expired "valid_until=2020-01-01T00:00:00 <= now="
expect must-fail-decision-expired HEAT-03 PASS

echo "== must-pass-stale-snapshot-refreshed (snapshot taken before HEAT-02's 120 s tap holds EXPIRED decisions; Core's live state is fine) =="
# The suite's start-of-run snapshot is 120 s old by HEAT-06. The old logic judged
# that snapshot and failed every device with TRVs (K31 BOSv1.5.1-rc1/rc3).
expect must-pass-stale-snapshot-refreshed HEAT-06 PASS
echo "== must-fail-refetch-empty (the re-read before HEAT-06 returns nothing: fail closed, do not fall back to the stale snapshot) =="
expect must-fail-refetch-empty HEAT-06 FAIL
expect_detail must-fail-refetch-empty "could not re-read Core's states right before the check"

echo "== must-pass-house-average-room (temperature_source: house_average, room_sensor null: no decision exists by ADR-0021 s3) =="
expect must-pass-house-average-room HEAT-06 PASS
expect must-pass-house-average-room HEAT-03 PASS
expect must-pass-house-average-room HEAT-07 PASS
expect_detail must-pass-house-average-room "2/2 valves hold sensor.hm_<ieee>_desired_offset"
echo "== must-fail-sensor-room-no-decision (room WITH a room_sensor, valve without a decision: still red) =="
expect must-fail-sensor-room-no-decision HEAT-06 FAIL
expect_detail must-fail-sensor-room-no-decision "sensor.hm_0x0cae5ffffeab11e9_desired_offset absent"

echo "== must-fail-decision-contract2 =="
expect must-fail-decision-contract2 HEAT-06 FAIL
expect_detail must-fail-decision-contract2 "contract=2 (want 1)"

echo "== must-fail-decision-missing (no sensor for one valve) =="
expect must-fail-decision-missing HEAT-06 FAIL
expect_detail must-fail-decision-missing "sensor.hm_0x0cae5ffffeab11e7_desired_offset absent"

echo "== must-fail-decision-unknown (state unknown — a retained discovery without a value) =="
expect must-fail-decision-unknown HEAT-06 FAIL
expect_detail must-fail-decision-unknown "state 'unknown' not numeric"

echo "== must-fail-liveness-stale (engine present, no hm_liveness row in 5m) =="
expect must-fail-liveness-stale HEAT-07 FAIL
expect_detail must-fail-liveness-stale "wohnzimmer: no hm_liveness row within 5m"
expect must-fail-liveness-stale HEAT-06 PASS

echo "== must-fail-liveness-refused (wrong credential → influx error) =="
expect must-fail-liveness-refused HEAT-07 FAIL
expect_detail must-fail-liveness-refused "influx refused"

echo "== must-fail-mqtt-storm-by-id (1.7.1 behaviour under the contract id: 24 connects) =="
expect must-fail-mqtt-storm-by-id HEAT-08 FAIL
expect_detail must-fail-mqtt-storm-by-id "24 with client id ga_hmvapp*"

echo "== must-fail-mqtt-storm-anon (1.7.1 behaviour under paho's random ids — caught by address) =="
expect must-fail-mqtt-storm-anon HEAT-08 FAIL
expect_detail must-fail-mqtt-storm-anon "1 with client id ga_hmvapp*, 25 from the engine's address"

echo "== must-skip-engine-young (engine up 4 min) =="
expect must-skip-engine-young HEAT-06 SKIP
expect_detail must-skip-engine-young "engine up < 15 min (Up 4 minutes)"
expect must-skip-engine-young HEAT-07 PASS

echo "== container prefix: BOSv1.6 app_ (base) AND the BOSv1.5.x prefix fallback; required add-ons missing = FAIL =="
for _r in ga_manager ga_mosquitto ga_influxdbv1; do
  expect base "HEAT-REQ-$_r" PASS
  expect must-pass-addon-prefix "HEAT-REQ-$_r" PASS
done
expect must-fail-required-missing HEAT-REQ-ga_mosquitto FAIL
expect must-fail-required-missing HEAT-REQ-ga_manager PASS
echo "== must-skip-no-engine (ga_hmvapp_addon not installed) =="
expect must-skip-no-engine HEAT-06 SKIP
expect must-skip-no-engine HEAT-07 SKIP
expect must-skip-no-engine HEAT-08 SKIP
expect_detail must-skip-no-engine "decision engine not installed — HEAT-06 needs ga_hmvapp_addon >= 2.0.0"
expect must-skip-no-engine HEAT-05 PASS
expect_detail must-skip-no-engine "ga_hmvapp_addon: container absent, not inspected"

echo "== must-skip-no-cred (engine present, credential not delivered) =="
expect must-skip-no-cred HEAT-07 SKIP
expect_detail must-skip-no-cred "no credential path for local InfluxDB from the host"
expect must-skip-no-cred HEAT-06 PASS

# HEAT-09 — the valves still ACCEPT a command. Both halves, because the failure
# this catches (a restored Zigbee network whose frame counter was reset) leaves
# the devices REPORTING perfectly: a suite that only proves the green path would
# have been green all afternoon on a flat whose radios were one-way.
expect must-pass-setpoint-accepted HEAT-09 PASS
expect must-fail-setpoint-ignored  HEAT-09 FAIL
expect_detail must-fail-setpoint-ignored "did not accept the setpoint"
expect_detail must-fail-setpoint-ignored "frame counter"
# and the base device, which carries no valve setpoint at all, must not be
# flagged: "nothing to write to" is not "the radio is dead". A red here would
# make the suite red on every unpaired bench device, which is how a check gets
# switched off.
expect base HEAT-09 SKIP
expect_detail base "nothing to write to"

# HEAT-12 — every room given back ITS OWN pre-suite mode (Odoo #1195). Judged
# twice: by the suite's verdict, and independently by where the fake Core's rooms
# END — read through the same shim after the suite has exited, so a suite that
# reports PASS over a room still on manual is caught here too.
# final_modes <fixture> → "entity=state ..." of the fake Core's rooms after the run
final_modes() {
  PATH="$FIXTURES/shim:$PATH" GA_HEAT_FIXTURE="$FIXTURES/$1" GA_HEAT_LIVE="$GA_HEAT_TMP/live.$1.json" \
    docker exec app_x_ga_manager sh -c 'curl http://supervisor/core/api/states' \
    | jq -r '[ .[] | select(.attributes.valves != null) | "\(.entity_id)=\(.state)" ] | join(" ")'
}
expect_final() {
  local fixture="$1" want="$2" got
  got="$(final_modes "$fixture")"
  ran=$((ran + 1))
  if [[ "$got" == "$want" ]]; then
    echo "  ok    $fixture rooms end as: $got"
  else
    echo "  FAIL  $fixture rooms end as: $got (expected $want)"
    printf '%s\n' "${OUT[$fixture]}" | sed 's/^/          | /'
    fails=$((fails + 1))
  fi
}
ROOMS_BEFORE="climate.wohnzimmer=auto climate.bad=heat"

echo "== must-pass-room-modes-restored (valve write → room manual; late report re-manuals it once; one room was manual BEFORE) =="
expect must-pass-room-modes-restored HEAT-09 PASS
expect must-pass-room-modes-restored HEAT-12 PASS
expect_detail must-pass-room-modes-restored "restore round 1: climate.wohnzimmer heat -> auto"
expect_detail must-pass-room-modes-restored "restore round 2: climate.wohnzimmer heat -> auto"
expect_final must-pass-room-modes-restored "$ROOMS_BEFORE"

echo "== must-fail-room-mode-refused (Core refuses set_hvac_mode: the room stays manual) =="
expect must-fail-room-mode-refused HEAT-12 FAIL
expect_detail must-fail-room-mode-refused "climate.wohnzimmer(before=auto now=heat)"
# the base device: nothing written, nothing to give back — and must not be flagged
expect base HEAT-12 PASS

# MUTATIONS of the LIVE room_modes.sh (rule 50/51: the specific guard must fire,
# and a pattern that no longer matches is a FAILURE, never a skip). Each runs the
# real test.sh next to a mutated copy of the library.
mutate() {
  local name="$1" from="$2" to="$3" want_detail="$4" want_final="$5" dir
  dir="$GA_HEAT_TMP/mut-$name"; mkdir -p "$dir/heating"
  ln -sfn "$HERE/../lib" "$dir/lib"
  cp "$SUITE" "$dir/heating/test.sh"
  cp "$HERE/room_modes.sh" "$dir/heating/room_modes.sh"
  ran=$((ran + 1))
  if ! grep -qF -- "$from" "$dir/heating/room_modes.sh"; then
    echo "  FAIL  mutation $name: pattern not found in room_modes.sh — the mutation is stale, fix it"
    fails=$((fails + 1)); return
  fi
  FROM="$from" TO="$to" perl -0pi -e 's/\Q$ENV{FROM}\E/$ENV{TO}/' "$dir/heating/room_modes.sh"
  local key="must-pass-room-modes-restored"
  unset "OUT[$key]"
  SUITE_OVERRIDE="$dir/heating/test.sh" run "$key"
  local v; v="$(verdict "$key" HEAT-12)"
  local fin; fin="$(final_modes "$key")"
  if [[ "$v" == FAIL ]] && grep <<<"${OUT[$key]}" -qF -- "$want_detail" && [[ "$fin" == "$want_final" ]]; then
    echo "  ok    mutation $name → HEAT-12 FAIL ($want_detail), rooms end as: $fin"
  else
    echo "  FAIL  mutation $name not caught by HEAT-12: verdict=$v, rooms end as: $fin"
    printf '%s\n' "${OUT[$key]}" | sed 's/^/          | /'
    fails=$((fails + 1))
  fi
  unset "OUT[$key]"
}
command -v perl >/dev/null || { echo "FATAL: perl missing (mutations)"; exit 1; }
echo "== mutations of room_modes.sh (each must turn HEAT-12 red) =="
mutate no-restore 'hrm_set_mode "$_room" "$_target" ||' ': ||' \
  "climate.wohnzimmer(before=auto now=heat)" "climate.wohnzimmer=heat climate.bad=heat"
mutate hard-auto '_target="$_pre"' '_target=auto' \
  "climate.bad(before=heat now=auto)" "climate.wohnzimmer=auto climate.bad=auto"
mutate one-shot '[ "$_wrote" -eq 0 ] && break' 'break' \
  "climate.wohnzimmer(before=auto now=heat)" "climate.wohnzimmer=heat climate.bad=heat"

# MUTATIONS of the LIVE test.sh itself (same discipline: the pattern must still be
# found, and the SPECIFIC check must go red).
# mutate_suite <name> <from> <to> <fixture> <id> <want-verdict> <want-detail>
mutate_suite() {
  local name="$1" from="$2" to="$3" fx="$4" id="$5" want="$6" detail="$7" dir
  dir="$GA_HEAT_TMP/mutsuite-$name"; mkdir -p "$dir/heating"
  ln -sfn "$HERE/../lib" "$dir/lib"
  cp "$SUITE" "$dir/heating/test.sh"; cp "$HERE/room_modes.sh" "$dir/heating/room_modes.sh"
  ran=$((ran + 1))
  if ! grep -qF -- "$from" "$dir/heating/test.sh"; then
    echo "  FAIL  suite mutation $name: pattern not found in test.sh - the mutation is stale, fix it"
    fails=$((fails + 1)); return
  fi
  FROM="$from" TO="$to" perl -0pi -e 's/\Q$ENV{FROM}\E/$ENV{TO}/' "$dir/heating/test.sh"
  unset "OUT[$fx]"
  SUITE_OVERRIDE="$dir/heating/test.sh" run "$fx"
  local v; v="$(verdict "$fx" "$id")"
  if [[ "$v" == "$want" ]] && grep <<<"${OUT[$fx]}" -qF -- "$detail"; then
    echo "  ok    suite mutation $name -> $fx/$id $v ($detail)"
  else
    echo "  FAIL  suite mutation $name not caught: $fx/$id verdict=$v (want $want / $detail)"
    printf '%s\n' "${OUT[$fx]}" | sed 's/^/          | /'
    fails=$((fails + 1))
  fi
  unset "OUT[$fx]"
}
echo "== mutations of test.sh (each must turn the specific check red/green as stated) =="
mutate_suite no-refresh 'refresh_states || {' ': || {' \
  must-pass-stale-snapshot-refreshed HEAT-06 FAIL "valid_until=2020-01-01T00:00:00 <= now="
mutate_suite sensor-selector-old 'if [ -n "$_rsws" ]; then echo "$_rws"' 'if [ -n "$_srcws" ] && [ "$_srcws" != valve ]; then echo "$_rws"' \
  must-pass-house-average-room HEAT-06 FAIL "sensor.hm_0x0cae5ffffeab11e9_desired_offset absent"

# HEAT-05's three halves, each backed by a mutation of the LIVE test.sh so that no
# verdict above is an accident of its fixture.
mutate_suite heat05-manager-shape-blind '|profile-apply: .+ <- [{]' '' \
  must-fail-manager-setpoint HEAT-05 PASS "ga_manager: 2 lines, 0 write lines, 0 setpoint/mode writes;"
mutate_suite heat05-manager-not-inspected 'for _slug in ga_hmvapp_addon ga_default_addon ga_manager; do' 'for _slug in ga_hmvapp_addon ga_default_addon; do' \
  must-fail-manager-setpoint HEAT-05 PASS "ga_default_addon: 0 lines, 0 write lines, 0 setpoint/mode writes;"
mutate_suite heat05-frost-floor-trips "_wk='occupied_heating_setpoint|" "_wk='frost_protection_temperature|occupied_heating_setpoint|" \
  must-pass-manager-frost-floor HEAT-05 FAIL "ga_manager: 3 lines, 2 write lines, 2 setpoint/mode writes;"
mutate_suite heat05-unreadable-ignored 'if [ "$_rc" -ne 0 ]; then' 'if false; then' \
  must-fail-log-unreadable HEAT-05 PASS "ga_manager: 1 lines, 0 write lines, 0 setpoint/mode writes;"
mutate_suite heat05-absent-manager-green 'container ABSENT, the add-on the frost-floor carve-out names cannot be inspected;"; _bad=1' 'container ABSENT, the add-on the frost-floor carve-out names cannot be inspected;"' \
  must-fail-manager-absent HEAT-05 PASS "ga_manager: container ABSENT"

echo "== no valve paired: HEAT-00 / HEAT-01 SKIP with the reason =="
expect must-skip-no-valve HEAT-00 SKIP
expect must-skip-no-valve HEAT-01 SKIP
expect_detail must-skip-no-valve "no valve paired (zigbee2mqtt database.db lists no thermostat); Core answered with none"
echo "== …and never when a valve is paired, or when it cannot be told (Odoo #2325) =="
expect must-fail-valve-paired-no-states HEAT-00 FAIL
expect must-fail-no-valve-core-unreadable HEAT-00 FAIL
expect must-fail-valve-db-unreadable HEAT-00 FAIL
expect must-fail-valve-unidentified HEAT-00 FAIL
expect must-fail-valve-only-in-registry HEAT-00 FAIL
# no coordinator line: the table is not the one zigbee2mqtt keeps, so "none" is unproven
expect must-fail-valve-no-coordinator HEAT-00 FAIL
# a thermostat known by its model alone (join without a cluster list) still counts
expect must-fail-valve-trvzb-no-clusters HEAT-00 FAIL
expect_detail must-fail-valve-trvzb-no-clusters "without a room (no area in Core's registry): 0x0cae5ffffeab3333"
expect must-fail-valve-trvzbt-no-clusters HEAT-00 FAIL
expect_detail must-fail-valve-trvzbt-no-clusters "without a room (no area in Core's registry): 0x0cae5ffffeab4444"
expect must-fail-valve-without-room HEAT-01 FAIL
expect_detail must-fail-valve-without-room "paired valve(s) without a room (no area in Core's registry): 0x0cae5ffffeab11e8"
expect base HEAT-01 PASS

# Fail closed on zero: a harness that inspected nothing is a failure, not a pass.
if (( ran == 0 )); then
  echo "FATAL: no expectations evaluated — fixtures or extraction broken"
  exit 1
fi

echo
if (( fails == 0 )); then
  echo "heating suite selftest: $ran/$ran expectations met (red AND green proven)"
  exit 0
fi
echo "heating suite selftest: $fails of $ran expectations FAILED"
exit 1
