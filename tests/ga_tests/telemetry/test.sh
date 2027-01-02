#!/bin/sh
# Telemetry test suite - runs ON the device
# Tests service health, consent gating, and environment setup.
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/../lib/test_helpers.sh"
# Journal checks over "the last 5 min" wait until boot noise has left the window
# (Odoo #1222). Without the lib (serial runner) they judge at once, as before.
if [ -f "$SCRIPT_DIR/../lib/boot_settle.sh" ]; then
  . "$SCRIPT_DIR/../lib/boot_settle.sh"
else
  echo "  NOTE  lib/boot_settle.sh not shipped: journal checks do not wait for boot to settle"
  settled_run_test() { run_test "$@"; }
fi

suite_start "Telemetry"

# =========================================================================
# Service health (existing TEL-01..12)
# =========================================================================

# Note: TEL-01/02 now depend on consent. If consent not given, services
# won't be running — that's CORRECT behavior. Use warn_test to avoid
# false failures on devices without consent.
CONSENT_STORE="/mnt/data/supervisor/homeassistant/.storage/greenautarky_telemetry"
METRICS_MARKER="/mnt/data/.ga-consent-metrics"
ERRORS_MARKER="/mnt/data/.ga-consent-error_logs"

if [ -f "$METRICS_MARKER" ]; then
  run_test "TEL-01" "Telegraf service running (consent given)" \
    "systemctl is-active telegraf"
else
  warn_test "TEL-01" "Telegraf service NOT running (no consent — expected)" \
    "! systemctl is-active telegraf"
fi

if [ -f "$ERRORS_MARKER" ]; then
  run_test "TEL-02" "Fluent-Bit service running (consent given)" \
    "systemctl is-active fluent-bit"
else
  warn_test "TEL-02" "Fluent-Bit service NOT running (no consent — expected)" \
    "! systemctl is-active fluent-bit"
fi

# TEL-03..06: Env files only exist if the service has started at least once.
# If consent was never given, services never ran → no env file → skip, not fail.
if [ -f /mnt/data/telegraf/env ]; then
  run_test "TEL-03" "GA_ENV set in telegraf env" \
    "grep -q 'GA_ENV=' /mnt/data/telegraf/env"
else
  skip_test "TEL-03" "GA_ENV in telegraf env" "service never started (no consent)"
fi

if [ -f /mnt/data/fluent-bit/env ]; then
  run_test "TEL-04" "GA_ENV set in fluent-bit env" \
    "grep -q 'GA_ENV=' /mnt/data/fluent-bit/env"
else
  skip_test "TEL-04" "GA_ENV in fluent-bit env" "service never started (no consent)"
fi

if [ -f /mnt/data/telegraf/env ]; then
  run_test "TEL-05" "DEVICE_UUID extracted (not unknown)" \
    "grep 'DEVICE_UUID=' /mnt/data/telegraf/env | grep -qv 'unknown'"
else
  skip_test "TEL-05" "DEVICE_UUID extracted" "service never started (no consent)"
fi


# Tier-1 (error logs) and tier-2 (metrics) shippers are consent-gated by design:
# telegraf has ConditionPathExists=/mnt/data/.ga-consent-metrics, fluent-bit
# (tier-1) has ConditionPathExists=/mnt/data/.ga-consent-error_logs. Without the
# marker the unit is inactive on purpose and its env file does not exist. Tests
# that assert on them must SKIP with the reason, not FAIL — on a fresh device
# without consent they were 12 structural reds (2026-09-02, K31 rc19).
_consent_metrics()    { [ -f /mnt/data/.ga-consent-metrics ]; }
_consent_error_logs() { [ -f /mnt/data/.ga-consent-error_logs ]; }
if _consent_metrics; then
  run_test "TEL-06" "DEVICE_UUID matches across services" \
    "[ \"$(grep DEVICE_UUID /mnt/data/telegraf/env 2>/dev/null)\" = \"$(grep DEVICE_UUID /mnt/data/fluent-bit/env 2>/dev/null)\" ]"
else
  skip_test "TEL-06" "DEVICE_UUID matches across services (tier-2 metrics consent not given — telegraf env does not exist by design)"
fi

run_test "TEL-07" "Telegraf config on rootfs" \
  "systemctl cat telegraf 2>/dev/null | grep -q '/etc/telegraf/telegraf.conf'"

run_test "TEL-08" "Fluent-Bit config on rootfs" \
  "systemctl cat fluent-bit 2>/dev/null | grep -q '/etc/fluent-bit/fluent-bit.conf'"

run_test "TEL-09" "Telegraf no persistent errors (last 5 min)" \
  "! journalctl -u telegraf --since '5 min ago' --no-pager -q 2>/dev/null | grep -qi 'error.*output\|failed to write'"

settled_run_test "TEL-10" "Fluent-Bit no persistent errors (last 5 min)" \
  "! journalctl -u fluent-bit --since '5 min ago' --no-pager -q 2>/dev/null | grep -qi 'error.*output\|connection refused'"

# The unit fallback for the env label is `unknown` (Odoo #1191): an env file
# that could not be read must never label a device dev or prod.
run_test "TEL-11" "Safe defaults in telegraf unit (GA_ENV=unknown, never dev/prod)" \
  "systemctl cat telegraf 2>/dev/null | grep -q 'Environment=.*GA_ENV=unknown'"

# =========================================================================
# Env label = the device's FLEET env (Odoo #1191, TEL-13..16)
# =========================================================================
# GA_ENV in the RUNNING shipper's environment is what fluent-bit substitutes
# into the Loki labels (tier-0 `env` + alias `ga_env`, tier-1 `env`) and what
# telegraf writes as the `env` tag. So these read /proc/<pid>/environ of the
# running process — the value actually on the wire — and compare it with the
# fleet env the device is provisioned into (GA_FLEET_ENV in ga-services.conf,
# baked then /mnt/data override, absent = prod), resolved independently here.
_fleet_env=$( (
  GA_FLEET_ENV=""
  [ -r /etc/ga-services.conf ] && . /etc/ga-services.conf
  [ -r /mnt/data/ga-services.conf ] && . /mnt/data/ga-services.conf
  echo "${GA_FLEET_ENV:-prod}" ) 2>/dev/null)
_proc_env() { # _proc_env <unit> -> GA_ENV of its running main process
  _pid=$(systemctl show -p MainPID --value "$1" 2>/dev/null)
  [ -n "$_pid" ] && [ "$_pid" != 0 ] && tr '\0' '\n' < "/proc/$_pid/environ" 2>/dev/null | sed -n 's/^GA_ENV=//p' | head -1
}

run_test "TEL-13" "resolver says the fleet env ($_fleet_env), not unknown" \
  "[ \"\$(/usr/libexec/ga-telemetry-env 2>/dev/null)\" = '$_fleet_env' ]"

if systemctl is-active -q fluent-bit-tier0; then
  run_test "TEL-14" "tier-0 fluent-bit runs with GA_ENV=$_fleet_env (its Loki env/ga_env labels)" \
    "[ \"\$(_proc_env fluent-bit-tier0)\" = '$_fleet_env' ]"
else
  run_test "TEL-14" "tier-0 fluent-bit running (always-on, no consent gate)" "false"
fi
if systemctl is-active -q fluent-bit; then
  run_test "TEL-15" "tier-1 fluent-bit runs with GA_ENV=$_fleet_env (its Loki env label)" \
    "[ \"\$(_proc_env fluent-bit)\" = '$_fleet_env' ]"
else
  skip_test "TEL-15" "tier-1 env label" "fluent-bit not running (error-log consent not given)"
fi
if systemctl is-active -q telegraf; then
  run_test "TEL-16" "telegraf runs with GA_ENV=$_fleet_env (its env tag)" \
    "[ \"\$(_proc_env telegraf)\" = '$_fleet_env' ]"
else
  skip_test "TEL-16" "telegraf env tag" "telegraf not running (metrics consent not given)"
fi

if [ -f /mnt/data/telegraf/env ]; then
  run_test_show "TEL-ENV" "Telegraf env file contents" \
    "cat /mnt/data/telegraf/env"
else
  skip_test "TEL-ENV" "Telegraf env file contents" "service never started (no consent)"
fi

skip_test "TEL-12" "ga-env.conf override works" "mutates state (restarts telegraf)"

# =========================================================================
# Consent gate script (TEL-20..27)
# =========================================================================

echo ""
echo "--- Consent gate ---"

run_test "TEL-20" "ga-telemetry-gate script exists on rootfs" \
  "test -x /usr/sbin/ga-telemetry-gate"

# TEL-21: No consent file → gate blocks
# Use temp dir to avoid touching real consent
TMPDIR_TEL=$(mktemp -d)
echo '{}' > "$TMPDIR_TEL/empty_store"

run_test "TEL-21" "gate blocks when no consent file exists" \
  "! STORE_PATH=/nonexistent/path /usr/sbin/ga-telemetry-gate metrics"

# TEL-22: metrics=false → gate blocks
echo '{"key":"greenautarky_telemetry","version":1,"data":{"error_logs":true,"metrics":false}}' \
  > "$TMPDIR_TEL/store_no_metrics"
run_test "TEL-22" "gate blocks when metrics=false" \
  "! STORE_PATH=$TMPDIR_TEL/store_no_metrics /usr/sbin/ga-telemetry-gate metrics"

# TEL-23: metrics=true → gate allows
echo '{"key":"greenautarky_telemetry","version":1,"data":{"error_logs":false,"metrics":true}}' \
  > "$TMPDIR_TEL/store_yes_metrics"
run_test "TEL-23" "gate allows when metrics=true" \
  "STORE_PATH=$TMPDIR_TEL/store_yes_metrics /usr/sbin/ga-telemetry-gate metrics"

# TEL-24: error_logs=false → gate blocks
run_test "TEL-24" "gate blocks when error_logs=false" \
  "! STORE_PATH=$TMPDIR_TEL/store_yes_metrics /usr/sbin/ga-telemetry-gate error_logs"

# TEL-25: error_logs=true → gate allows
run_test "TEL-25" "gate allows when error_logs=true" \
  "STORE_PATH=$TMPDIR_TEL/store_no_metrics /usr/sbin/ga-telemetry-gate error_logs"

# TEL-26: GA_TELEMETRY_FORCE=1 bypasses consent
run_test "TEL-26" "GA_TELEMETRY_FORCE=1 bypasses consent check" \
  "GA_TELEMETRY_FORCE=1 STORE_PATH=/nonexistent /usr/sbin/ga-telemetry-gate metrics"

# TEL-27: write mode creates correct markers (use temp MARKER_DIR to avoid side effects)
# MARKER_DIR env var override requires the updated ga-telemetry-gate script.
echo '{"key":"greenautarky_telemetry","version":1,"data":{"error_logs":true,"metrics":true}}' \
  > "$TMPDIR_TEL/store_both"
GATE_BIN="/usr/sbin/ga-telemetry-gate"
if grep -q 'MARKER_DIR:-' "$GATE_BIN" 2>/dev/null; then
  run_test "TEL-27" "write mode creates markers in temp dir" \
    "STORE_PATH=$TMPDIR_TEL/store_both MARKER_DIR=$TMPDIR_TEL $GATE_BIN write && test -f $TMPDIR_TEL/.ga-consent-metrics && test -f $TMPDIR_TEL/.ga-consent-error_logs"
else
  # Old rootfs without MARKER_DIR support — test write without side-effect check
  run_test "TEL-27" "write mode accepted (no crash)" \
    "STORE_PATH=$TMPDIR_TEL/store_both $GATE_BIN write"
  # Clean up markers that leaked to /mnt/data
  rm -f /mnt/data/.ga-consent-metrics /mnt/data/.ga-consent-error_logs 2>/dev/null
fi

rm -rf "$TMPDIR_TEL"

# =========================================================================
# Consent service (TEL-30..32)
# =========================================================================

echo ""
echo "--- Consent service ---"

run_test "TEL-30" "ga-telemetry-consent.service ran successfully" \
  "systemctl is-active ga-telemetry-consent || systemctl show ga-telemetry-consent -p ActiveState --value 2>/dev/null | grep -q 'active'"

# TEL-31/32: Marker files match actual consent.
#
# The store carries TWO representations and they can disagree:
#   v2 (canonical)  data.tiers.tier2.value  = metrics     (telegraf)
#                   data.tiers.tier1.value  = error_logs  (fluent-bit)
#   v1 (legacy)     data.metrics / data.error_logs
#
# set-telemetry-consent writes only the tiers and leaves the legacy fields at
# whatever they were, so a device with consent granted through the job reads
# tiers=true / legacy=false. Reading the legacy fields — as this did — then
# asserts "marker must be ABSENT" on a device where consent is genuinely
# granted and the marker is correctly present. The test failed and the device
# was right.
#
# Read the canonical tiers first, fall back to the legacy fields for older
# devices that only have those, and assert separately that the two agree
# wherever both exist. That disagreement is a real defect (Odoo #642): anything
# still reading the legacy fields tells a user telemetry is off while it runs.
_tier_val() {  # $1 = tier key -> true|false|"" (canonical v2)
  # The store is pretty-printed, so "tier2": { ... "value": true ... } spans
  # several lines and a line-oriented sed silently matches nothing — which
  # reads exactly like "this device has no tiers". Flatten first.
  tr -d '\n' < "$CONSENT_STORE" 2>/dev/null \
    | sed -n "s/.*\"$1\"[[:space:]]*:[[:space:]]*{[^}]*\"value\"[[:space:]]*:[[:space:]]*\(true\|false\).*/\1/p" \
    | tail -1
}
_legacy_val() {  # $1 = flat key -> true|false|"" (legacy v1)
  sed -n "s/.*\"$1\"[[:space:]]*:[[:space:]]*\(true\|false\).*/\1/p" \
    "$CONSENT_STORE" 2>/dev/null | tail -1
}

if [ -f "$CONSENT_STORE" ]; then
  METRICS_TIER=$(_tier_val tier2); ERRORS_TIER=$(_tier_val tier1)
  METRICS_LEG=$(_legacy_val metrics); ERRORS_LEG=$(_legacy_val error_logs)
  METRICS_VAL="${METRICS_TIER:-$METRICS_LEG}"
  ERRORS_VAL="${ERRORS_TIER:-$ERRORS_LEG}"
  echo "      consent: metrics=${METRICS_VAL:-unset} (tier2=${METRICS_TIER:-none} legacy=${METRICS_LEG:-none})"
  echo "      consent: error_logs=${ERRORS_VAL:-unset} (tier1=${ERRORS_TIER:-none} legacy=${ERRORS_LEG:-none})"

  if [ "$METRICS_VAL" = "true" ]; then
    run_test "TEL-31" "consent marker for metrics exists (consent=true)" \
      "test -f $METRICS_MARKER"
  else
    run_test "TEL-31" "consent marker for metrics absent (consent=false)" \
      "test ! -f $METRICS_MARKER"
  fi

  if [ "$ERRORS_VAL" = "true" ]; then
    run_test "TEL-32" "consent marker for error_logs exists (consent=true)" \
      "test -f $ERRORS_MARKER"
  else
    run_test "TEL-32" "consent marker for error_logs absent (consent=false)" \
      "test ! -f $ERRORS_MARKER"
  fi

  # TEL-33: the two representations must not contradict each other. Skipped —
  # not passed — when a device carries only one of them, because "we could not
  # compare" and "they agree" are different results.
  if [ -n "$METRICS_TIER" ] && [ -n "$METRICS_LEG" ]; then
    run_test "TEL-40a" "consent store: tier2 and legacy metrics agree" \
      "[ \"$METRICS_TIER\" = \"$METRICS_LEG\" ]"
  else
    skip_test "TEL-40a" "tier2 vs legacy metrics" "device carries only one representation"
  fi
  if [ -n "$ERRORS_TIER" ] && [ -n "$ERRORS_LEG" ]; then
    run_test "TEL-40b" "consent store: tier1 and legacy error_logs agree" \
      "[ \"$ERRORS_TIER\" = \"$ERRORS_LEG\" ]"
  else
    skip_test "TEL-40b" "tier1 vs legacy error_logs" "device carries only one representation"
  fi
else
  warn_test "TEL-31" "consent store not found (device not onboarded)" "false"
  warn_test "TEL-32" "consent store not found (device not onboarded)" "false"
fi

# =========================================================================
# Service gating (TEL-33..36)
# =========================================================================

echo ""
echo "--- Service gating ---"

run_test "TEL-33" "telegraf.service has ConditionPathExists" \
  "systemctl cat telegraf 2>/dev/null | grep -q 'ConditionPathExists.*ga-consent-metrics'"

run_test "TEL-34" "fluent-bit.service has ConditionPathExists" \
  "systemctl cat fluent-bit 2>/dev/null | grep -q 'ConditionPathExists.*ga-consent-error_logs'"

# TEL-35: Telegraf running ↔ marker exists (consistency check)
# Four states: active+marker=OK, inactive+no_marker=OK, active+no_marker=BAD, inactive+marker=WARN
TEL_ACTIVE=$(systemctl is-active telegraf 2>/dev/null)
if [ "$TEL_ACTIVE" = "active" ] && [ ! -f "$METRICS_MARKER" ]; then
  run_test "TEL-35" "telegraf NOT running without consent marker" "false"
elif [ "$TEL_ACTIVE" = "active" ] && [ -f "$METRICS_MARKER" ]; then
  run_test "TEL-35" "telegraf running with consent marker" "true"
elif [ "$TEL_ACTIVE" != "active" ] && [ ! -f "$METRICS_MARKER" ]; then
  run_test "TEL-35" "telegraf not running, no consent marker (consistent)" "true"
else
  # Marker exists but service not running — startup issue or recent consent change
  warn_test "TEL-35" "telegraf not running despite consent marker (check logs)" "false"
fi

# TEL-36: Fluent-Bit running ↔ marker exists
FB_ACTIVE=$(systemctl is-active fluent-bit 2>/dev/null)
if [ "$FB_ACTIVE" = "active" ] && [ ! -f "$ERRORS_MARKER" ]; then
  run_test "TEL-36" "fluent-bit NOT running without consent marker" "false"
elif [ "$FB_ACTIVE" = "active" ] && [ -f "$ERRORS_MARKER" ]; then
  run_test "TEL-36" "fluent-bit running with consent marker" "true"
elif [ "$FB_ACTIVE" != "active" ] && [ ! -f "$ERRORS_MARKER" ]; then
  run_test "TEL-36" "fluent-bit not running, no consent marker (consistent)" "true"
else
  warn_test "TEL-36" "fluent-bit not running despite consent marker (check logs)" "false"
fi

# =========================================================================
# Consent file format (TEL-37..38)
# =========================================================================

echo ""
echo "--- Consent file validation ---"

if [ -f "$CONSENT_STORE" ]; then
  # TEL-37: Valid JSON (basic check — BusyBox has no jq)
  run_test "TEL-37" "consent file is parseable (has data key)" \
    "grep -q '\"data\"' $CONSENT_STORE"

  # TEL-38: HA storage wrapper format
  run_test "TEL-38" "consent file has HA storage wrapper (key + version)" \
    "grep -q '\"key\".*greenautarky_telemetry' $CONSENT_STORE && grep -q '\"version\"' $CONSENT_STORE"
else
  skip_test "TEL-37" "consent file format" "not yet onboarded"
  skip_test "TEL-38" "consent file HA wrapper" "not yet onboarded"
fi

# TEL-39/40: a consent decision takes effect when made, not at the next boot.
# The watcher re-runs the gate on every save of the consent store and the
# apply script starts/stops the shippers. Measured red on K31 rc40 2026-09-17
# (store tier2=true, no marker, telegraf inactive) and green with the watcher
# (markers + telegraf followed within 8 s, one run per change, no loop).
run_test "TEL-39" "consent watcher active (ga-telemetry-consent-refresh.path)" \
  "systemctl is-active ga-telemetry-consent-refresh.path"
run_test "TEL-40" "consent apply script present and executable" \
  "test -x /usr/sbin/ga-telemetry-consent-apply"

suite_end
