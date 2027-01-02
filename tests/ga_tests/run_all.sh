#!/bin/sh
# run_all.sh - Execute GA test suites on the device
# This script runs directly on the device (via SSH or serial).
#
# Usage (on device):
#   sh /tmp/ga_tests/run_all.sh                    # all device tests
#   sh /tmp/ga_tests/run_all.sh crash_detection     # specific suites
#   sh /tmp/ga_tests/run_all.sh --category device   # by category
#   sh /tmp/ga_tests/run_all.sh --category emu      # emulation-safe tests
#
# Categories:
#   build  - runs during ga_build.sh (use run_build_tests.sh instead)
#   emu    - safe to run in QEMU/emulation (no real hardware needed)
#   device - needs real iHost hardware, network, Docker, HA running
#   all    - all device+emu tests (default)
#
# Exit code = total number of failures (0 = all pass), capped at 255 and
# never 0 when anything failed

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

# Test suites by category
# - emu    = safe to run in QEMU / emulation (no real hardware needed).
#            NB: the qemu CI lane this comment used to name (qemu-ci.yml)
#            no longer exists. The subset of these that need nothing but
#            sh + jq (share_publish, rauc_slots) is gated per-PR by the
#            `host-suites` job in .github/workflows/lint.yml instead.
# - device = needs real iHost hardware, network, Docker, HA running.
# - all    = union; used when no category is specified.
SUITES_EMU="environment crash_detection boot_timing disk_guard supervisor_health share_publish rauc_slots rauc_mirror_slot stage_components publish_services lte_standby usb_net_posture"
# usb_net_posture is NOT here: it reads the source tree (cmdline.txt, the udev
# rule, NetworkManager.conf), which run_device_tests.sh does not ship — on a
# device it produced six failures and four vacuous red-proofs. It stays in
# SUITES_EMU/SUITES_ALL, which run from a checkout.
# The *_device suites of 2026-11-17 (standing rule: every feature gets an on-device test)
# carry a non-destructive half that always runs and a destructive half behind
# GA_TEST_DESTRUCTIVE=1 (never set by a default run; see lib/test_helpers.sh ga_destructive).
# idle_perf runs BEFORE stress: the 5-min load average and per-process CPU it
# measures were still carrying the stress suite (K31 rc19+rc20: IDLE-04 got 2.96
# and 3.01 right after stress — an ordering artefact, not an idle device).
SUITES_DEVICE="os_integrity ssh_access addons_running versions_running heating zigbee_new_models ha_influxdb health ha_config_applied telemetry network ping config_verify dns_config supervisor_hosts onboarding ga_frontend_bundle provisioning tailscale watchdog idle_perf stress telemetry_buffering hardware openstick ota_update connectivity_recorder rc19_device firewall audio_disabled rauc_slots ethernet_force lte_standby host_control_device root_shadow cloud_lane telemetry_profile mesh_watchdog telegraf_buffer_guard hw_iodomain ga_manager_guard_device ga_manager_stop uplink_device ota_identity_device resident_info_device baked_boot_device storage_watchdog_device uplink_lte_builtin_device uplink_one_owner_device ota_resume_device consent_reset_device pin_reset_device journal_trail_device pstore_device ethernet_withdraw_device uplink_handover_device"
SUITES_ALL="crash_detection os_integrity ssh_access addons_running versions_running heating zigbee_new_models ha_influxdb health ha_config_applied telemetry environment network ping boot_timing disk_guard watchdog config_verify dns_config supervisor_hosts idle_perf stress onboarding ga_frontend_bundle provisioning tailscale telemetry_buffering hardware openstick ota_update supervisor_health connectivity_recorder rc19_device firewall share_publish audio_disabled rauc_slots rauc_mirror_slot stage_components ethernet_force publish_services lte_standby usb_net_posture host_control_device root_shadow cloud_lane telemetry_profile mesh_watchdog telegraf_buffer_guard hw_iodomain ga_manager_guard_device ga_manager_stop uplink_device ota_identity_device resident_info_device baked_boot_device storage_watchdog_device uplink_lte_builtin_device uplink_one_owner_device ota_resume_device consent_reset_device pin_reset_device journal_trail_device pstore_device ethernet_withdraw_device uplink_handover_device"

# Every suite directory is EITHER in a category above OR named here, with the
# reason. Nothing else is allowed, and `--selftest` proves it — otherwise a
# suite that is simply forgotten looks exactly like one that is excluded on
# purpose. Paid for on 2026-09-22: ssh_access shipped with the OpenSSH swap,
# carried the two checks that catch its boot-time traps, and never ran in a
# full device pass because no list mentioned it; the run still reported
# "ALL PASS" over the suites it did know.
SUITES_EXCLUDED="
  emmc_erase      destructive: wipes the eMMC, only for a deliberate first-boot test
  power_cycle     destructive: cuts power in a loop, host-side bench fixture
  reboot          destructive: reboots the device, host-side, run on demand
  e2e_user_flows  own lane: run_e2e_tests.sh, needs a resident account
  enroll_env      host suite: CI lint.yml host-suites
  ota_bundle_name host suite: CI lint.yml host-suites — ga-rauc-install asks for the bundle name of its board (#1631)
  telemetry_env   host suite: CI lint.yml host-suites — env label from the fleet env (#1191); the device half is TEL-13..16 in telemetry
  addon_prime     host suite: CI lint.yml host-suites — ga-addon-prime against both ha CLI generations (stub hassio_cli)
  data_root       host suite: CI lint.yml (step DR) — ga-data-root.sh resolver (apps/addons/both/neither) + real consumers on an apps-only tree (#1610)
  ihost_root_password host suite: CI lint.yml host-suites — the iHost root-password bake wiring (static, no device)
  dsgw_console    host suite: CI lint.yml host-suites — DSGW-210 consoles follow the iHost model (ADR-0039), static + fixture
  wifi_probe_verdict host suite: CI lint.yml host-suites — HW-02b's fixtures
  device_run_lock host suite: CI lint.yml host-suites — the runner's one-run-per-device lock
  uplink_ladder   host suite: CI lint.yml host-suites
  link_repair     host suite: CI lint.yml host-suites — the ladder's last rung, ga-recover, action log (#2112)
  wifi_watchdog   host suite: CI lint.yml host-suites — the real ga-wifi-watchdog escalation against a stub ga-recover (#2112)
  watchdog_log    host suite: CI lint.yml host-suites — ga-watchdog-log (#2112)
  disk_guard_tmp  host suite: CI lint.yml host-suites — needs bubblewrap; on-device checks are disk_guard (#2112)
  ethernet_withdraw host suite: CI lint.yml host-suites — the resident's Ethernet withdrawal guard + request bridge (#2226); on-device half is ethernet_withdraw_device
  wifi_regdom     host suite: CI lint.yml host-suites — ga-wifi-regdom (#2183); its device.sh runs by hand on a DSGW
  lora_gate       host suite: CI lint.yml host-suites — ga-lora-gate (#2183 c); on-device: enable via /mnt/boot/ga-lora on a DSGW
  dsgw_bluetooth_gate host suite: CI lint.yml host-suites — DSGW ga-bluetooth-gate (#2176); on-device: enable via /mnt/boot/ga-bluetooth on a DSGW
  rtw88_blob      host suite: CI lint.yml host-suites — DSGW post-build keeps one rtw88 blob (#2186); device.sh by hand on a DSGW
  openstick_one_owner host suite: CI lint.yml host-suites — the openstick timer never switches the uplink, ladder owns it; NetBird nudge (#2228)
  uplink_units    host suite: CI lint.yml host-suites
  uplink_handover host suite: CI lint.yml job uplink-handover (simulated handovers + meta-tests + fault injector self-test, Odoo #2239); its device half is uplink_handover_device (opt-in, bench only)
  ga_manager_guard host suite: CI lint.yml host-suites - ga-manager-guard (watchdog toggle + revive) against a stub hassio_cli (#2166)
  firewall_lan_scan host suite: CI lint.yml host-suites — nmap -oG judged against lan_open_ports.<board> (#2193); live: lan_scan.sh <ip> <board> from a LAN host
  board_components host suite: CI lint.yml host-suites — components_<board>: staged on that board only (sync, ga_build pre-flight, image check; #2187)
  lte_rat         host suite: CI lint.yml host-suites — dsgw210-lte-rat.sh reads, never writes, the BG96 RAT config (#2187)
  power_loss      host suite: CI lint.yml host-suites — dsgw210-power-loss: input power lost = emergency shutdown (#2274); on-device: cut the USB power of a DSGW with a battery
  board_conf      host suite: CI lint.yml host-suites — per-board values (ga-board.conf, USB port allowlist) of the shared scripts; its device.sh (USB port allowlist, #2189) by hand on a DSGW
  share_writers   host suite: CI lint.yml host-suites — needs bubblewrap, drives the writers in a sandbox
  host_control    host suite: CI lint.yml host-suites — needs bubblewrap, drives the host control units in a sandbox (ADR-0041)
  ota_fetch       host suite: CI lint.yml host-suites — needs bubblewrap, drives ga-resolve-ota + ga-rauc-install in a sandbox
  ota_resume      host suite: CI lint.yml host-suites — needs a network+PID namespace, real curl against a Range/ETag fixture store (#2136)
  apparmor_profile host suite: CI lint.yml host-suites
  update_hosts    host suite: CI lint.yml host-suites — runs ga-update-hosts against a model of the AppArmor-confined Supervisor
  hassos_supervisor_channel host suite: CI lint.yml host-suites — sources the launcher functions-only
  device_features on demand: feature surface, not a per-run gate
  ha_init         superseded by ha_config_applied on the device lane
  netbird_reg     on demand: registration is proven by enrolment itself
  services_config superseded by publish_services on the device lane
  ota_trust       on demand, device-only: needs a throwaway-signed bundle staged first (make-throwaway-bundle.sh); verdict logic runs in CI host-suites
  ota_delta       host suite: CI lint.yml host-suites — OS delta bundle generator + install hook, armv7 decoder under qemu-user (ADR-0056)
  oci_delta_pin   host suite: CI lint.yml host-suites — pin machinery of the static ga-oci-delta-apply decoder (WP6 container delta)
  container_delta_index  host suite: CI lint.yml host-suites — container-delta index generator + checker + must-flag fixtures (WP6 W1b/c)
"

selftest() {
  rc=0
  for d in "$SCRIPT_DIR"/*/test.sh; do
    [ -e "$d" ] || continue
    name=$(basename "$(dirname "$d")")
    if echo " $SUITES_ALL " | grep -q " $name "; then continue; fi
    if echo "$SUITES_EXCLUDED" | awk '{print $1}' | grep -qx "$name"; then continue; fi
    echo "FAIL: suite '$name' has a test.sh but is in no category and in no exclusion — add it to SUITES_DEVICE/SUITES_ALL or to SUITES_EXCLUDED with a reason" >&2
    rc=1
  done
  n=$(ls -d "$SCRIPT_DIR"/*/test.sh 2>/dev/null | wc -l)
  if [ "$n" -lt 10 ]; then
    echo "FAIL: found $n suites — the glob is broken, refusing to report a pass over nothing" >&2
    rc=1
  fi
  [ "$rc" = 0 ] && echo "OK: all $n suite directories are registered or explicitly excluded"
  return $rc
}


# Parse arguments
CATEGORY=""
SUITES=""
for arg in "$@"; do
  case "$arg" in
    --selftest) selftest; exit $? ;;
    --category) CATEGORY="next" ;;
    *)
      if [ "$CATEGORY" = "next" ]; then
        case "$arg" in
          emu)    SUITES="$SUITES_EMU" ;;
          device) SUITES="$SUITES_DEVICE" ;;
          all)    SUITES="$SUITES_ALL" ;;
          *)      echo "Unknown category: $arg (use: emu, device, all)"; exit 1 ;;
        esac
        CATEGORY=""
      else
        case "$arg" in
          emu|device|all)
            # A bare category name is not a suite: it would be looked up as a
            # directory, skipped as "no test.sh found", and the run would end
            # in "ALL PASS (0 tests)". Refuse it instead of passing an empty run.
            echo "ERROR: '$arg' is a category, not a suite — use: --category $arg" >&2
            exit 2 ;;
        esac
        SUITES="${SUITES:+$SUITES }$arg"
      fi
      ;;
  esac
done
SUITES="${SUITES:-$SUITES_ALL}"

TOTAL_PASS=0
TOTAL_FAIL=0
TOTAL_SKIP=0
EXIT=0
SUITE_RESULTS=""

# Gather device info for report header
_hostname=$(hostname 2>/dev/null || echo "unknown")
_date=$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null || date 2>/dev/null)
_build_id=$(cat /etc/ga-build-id 2>/dev/null || echo "unknown")
_ga_env=$(. /etc/ga-env.conf 2>/dev/null && echo "$GA_ENV" || echo "unknown")
_kernel=$(uname -r 2>/dev/null || echo "unknown")
_uptime=$(uptime 2>/dev/null | sed 's/.*up /up /' | sed 's/,.*load/ load/' || echo "unknown")
_mem_total=$(awk '/^MemTotal:/ {printf "%d MB", $2/1024}' /proc/meminfo 2>/dev/null || echo "unknown")
_ha_ver=$(docker inspect homeassistant 2>/dev/null | grep -o '"io.hass.version":"[^"]*"' | head -1 | cut -d'"' -f4 || echo "unknown")
# Identity-derived devices (ADR-0010) never have the legacy label file; the
# canonical identity is the ga_manager-private ga-identity.json. Same fallback
# chain as ga-fluent-bit-env, so the report names the device it ran on.
_device_label=$(cat /etc/ga-device-label 2>/dev/null \
  || cat /mnt/data/ga-device-label 2>/dev/null \
  || sed -n 's/.*"device_id": *"\([^"]*\)".*/\1/p' /mnt/data/supervisor/*/data/*_ga_manager/ga-identity.json 2>/dev/null | head -1)
_device_label=${_device_label:-unknown}
_os_version=$(. /etc/os-release 2>/dev/null && echo "${GA_BUILD_TIMESTAMP:-unknown}" || echo "unknown")
# Home Assistant's port, resolved ONCE for the whole run and exported to every
# suite (ADR-0038: Core 2026.8+ serves on :80, older Core on :8123). A suite
# that finds it unresolved records its own failure; see lib/ha_port.sh.
. "$SCRIPT_DIR/lib/ha_port.sh"
_ga_ha_port_resolve 2>/dev/null || true
# Preflight helper: wait for the APPS inside the containers, not just for the
# containers to be Up (lib/app_ready.sh). Guarded: the serial-console runner
# ships libs one by one, and sourcing a missing file ends a POSIX shell.
[ -f "$SCRIPT_DIR/lib/app_ready.sh" ] && . "$SCRIPT_DIR/lib/app_ready.sh"
_ha_port_line=$(ga_ha_port_explain)

echo "=============================================="
echo "  GA OS Test Runner"
echo "  Device:   $_device_label"
echo "  Host:     $_hostname"
echo "  Date:     $_date"
echo "  Build:    $_build_id"
echo "  OS Ver:   $_os_version"
echo "  Env:      $_ga_env"
echo "  Kernel:   $_kernel"
echo "  RAM:      $_mem_total"
echo "  HA Core:  $_ha_ver"
echo "  HA port:  $_ha_port_line"
echo "  Uptime:   $_uptime"
echo "  Suites:   $SUITES"
echo "=============================================="

# Preflight: a container reads Up long before its app listens (InfluxDB /ping,
# Core's API). Suites that start in that gap fail for a timing reason. Bounded
# (GA_PREFLIGHT_TIMEOUT, default 300 s). When it runs out the suites run all the
# same - one dead app must not hide every other result, os_integrity included -
# and the preflight counts as one failure with its own report row.
# GA_PREFLIGHT=0 skips the wait (an operator who knows an app is down on purpose).
PREFLIGHT_FAIL=0
if [ "${GA_PREFLIGHT:-1}" != "0" ]; then
  echo ""
  echo "=== preflight ==="
  if ! command -v ga_wait_apps_ready >/dev/null 2>&1; then
    echo "  WARNING: lib/app_ready.sh was not shipped - apps are NOT waited for"
  elif ! ga_wait_apps_ready; then
    echo "  PREFLIGHT FAILED - running the suites anyway; counted as one failure."
    echo "  Read failures that name these apps with that in mind (GA_PREFLIGHT=0 skips the wait)."
    PREFLIGHT_FAIL=1
    TOTAL_FAIL=1
    EXIT=1
    SUITE_RESULTS="PREFLIGHT|0|1|0|FAIL\n"
  fi
fi

# A suite's output is shown when the suite ends. lib/boot_settle.sh may wait for
# minutes, so the suites that use it get this runner's stdout as fd 3 to say so.
# Only they: a process any other suite leaves behind must not hold the session.
exec 4>&1

for suite in $SUITES; do
  test_script="$SCRIPT_DIR/$suite/test.sh"
  if [ ! -f "$test_script" ]; then
    echo ""
    echo "=== $suite ==="
    echo "  SKIP  (no test.sh found)"
    SUITE_RESULTS="${SUITE_RESULTS}${suite}|0|0|1|SKIP\n"
    continue
  fi

  # Run in subshell, capture output
  if grep -q 'boot_settle\.sh' "$test_script"; then
    output=$(sh "$test_script" 2>&1 3>&4 4>&-)
  else
    output=$(sh "$test_script" 2>&1 4>&-)
  fi
  rc=$?
  echo "$output"

  # Extract counts from JSON line emitted by suite_end
  json=$(echo "$output" | grep '^{"suite"' | tail -1)
  if [ -n "$json" ]; then
    p=$(echo "$json" | sed 's/.*"pass":\([0-9]*\).*/\1/')
    f=$(echo "$json" | sed 's/.*"fail":\([0-9]*\).*/\1/')
    s=$(echo "$json" | sed 's/.*"skip":\([0-9]*\).*/\1/')
    TOTAL_PASS=$((TOTAL_PASS + p))
    TOTAL_FAIL=$((TOTAL_FAIL + f))
    TOTAL_SKIP=$((TOTAL_SKIP + s))
    if [ "$f" -gt 0 ]; then
      status="FAIL"
    else
      status="PASS"
    fi
    SUITE_RESULTS="${SUITE_RESULTS}${suite}|${p}|${f}|${s}|${status}\n"
  fi

  [ "$rc" -ne 0 ] && EXIT=$((EXIT + rc))
done

TOTAL=$((TOTAL_PASS + TOTAL_FAIL + TOTAL_SKIP))

echo ""
echo "=============================================="
echo "  TEST REPORT"
echo "=============================================="
echo ""
echo "  Device:   $_device_label ($_ga_env)"
echo "  Host:     $_hostname"
echo "  Build:    $_build_id"
echo "  OS Ver:   $_os_version"
echo "  HA Core:  $_ha_ver"
echo "  Date:     $_date"
echo ""
echo "  Suite               Pass  Fail  Skip  Status"
echo "  ────────────────────────────────────────────"
printf "$SUITE_RESULTS" | while IFS='|' read -r name p f s st; do
  [ -z "$name" ] && continue
  printf "  %-20s %4s  %4s  %4s  %s\n" "$name" "$p" "$f" "$s" "$st"
done
echo "  ────────────────────────────────────────────"
printf "  %-20s %4s  %4s  %4s\n" "TOTAL" "$TOTAL_PASS" "$TOTAL_FAIL" "$TOTAL_SKIP"
echo ""
if [ "$((TOTAL_PASS + TOTAL_FAIL - PREFLIGHT_FAIL))" -eq 0 ]; then
  # Zero executed tests is not a pass. A suite name that resolves to no test.sh,
  # a wrong argument, or a tree that shipped without its suites all end here —
  # and each of them used to print "ALL PASS (0 tests)" with exit 0.
  _result="NONE"
  echo "  Result: NO TESTS RAN ($TOTAL_SKIP skipped) — refusing to report a pass over zero tests"
  EXIT=$((EXIT + 2))
elif [ "$TOTAL_FAIL" -eq 0 ]; then
  _result="PASS"
  echo "  Result: ALL PASS ($TOTAL tests)"
else
  _result="FAIL"
  echo "  Result: ${TOTAL_FAIL} FAILURES ($TOTAL tests)"
fi
echo "=============================================="

# An exit status is 8 bits. EXIT is a SUM of failures, so exactly 256 (or 512…)
# would leave the process as exit 0 — a red run reporting green to every caller
# that reads the code (run_device_tests.sh, the release-train testgate). A suite
# with 256 failures already wraps to 0 on its own exit, so the counted failures
# decide too, not only the codes.
[ "$EXIT" -gt 255 ] && EXIT=255
[ "$TOTAL_FAIL" -gt 0 ] && [ "$EXIT" -eq 0 ] && EXIT=1
exit $EXIT
