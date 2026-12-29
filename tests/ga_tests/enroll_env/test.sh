#!/bin/sh
# ga-enroll — the device declares its fleet environment (ADR-0027 D4).
#
# Host-side suite: drives the REAL /usr/libexec/ga-enroll script with every
# device path moved into a temp dir (GA_ENROLL_* hooks) and a stub `curl` on
# PATH that records the payload it was asked to POST and answers like the
# fleet-manager. Nothing is mocked INSIDE the script — the seam under test is
# the payload the device sends and the state file it publishes.
#
#   ENV-FE-01  absent GA_FLEET_ENV → payload says fleet_env=prod   (absent means production)
#   ENV-FE-02  override GA_FLEET_ENV=staging → fleet_env=staging   (the runbook's seed)
#   ENV-FE-03  the bridge state file carries fleet_env too
#   ENV-FE-04  a value that is neither prod nor staging → exit 1, NO request made
#   ENV-FE-05  …and the error names the override file
#   ENV-FE-06  the baked default file does not set GA_FLEET_ENV (absent = prod, by construction)
#   ENV-FE-09  a PARTIAL override (only GA_FLEET_ENV) still enrols — it LAYERS on
#              the baked default instead of replacing it
#   ENV-FE-10  …and keeps the baked host, so the request still has a destination
#   ENV-FE-14..21  board seed requirement (Odoo #1700): the DSGW board file (read LIVE)
#              makes an absent/empty GA_FLEET_ENV a loud refusal, never prod; staging and
#              explicit prod still enrol; the iHost (no board file) is unchanged
#   ENV-RT-01..06  incomplete enrolment (no mesh IP / no creds) exits 1 so the unit retries (Odoo #2005)
#   ENV-FE-11  with the key in NEITHER file the skip is LOUD and names the cause
#   ENV-EP-01..09  the fleet endpoint reaches ga_manager through ITS OWN data directory
#              (ga-gm-host-fleet), never only through the /share bridge that any add-on can
#              rewrite: root-only source record, private publish, no secrets, symlink-safe,
#              fresh-device path (directory appears later), failure is loud
#
# Needs sh, jq, coreutils. No device.
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/../lib/test_helpers.sh"
# The shared ga-services.conf loader the scripts under test source (device path: /usr/libexec).
export GA_SERVICES_CONF_LIB="${GA_SERVICES_CONF_LIB:-$SCRIPT_DIR/../../../buildroot-external/rootfs-overlay/usr/libexec/ga-services-conf.sh}"

suite_start "ga-enroll fleet_env (ADR-0027)"

ENROLL="/usr/libexec/ga-enroll"
[ -x "$ENROLL" ] || ENROLL="$SCRIPT_DIR/../../../buildroot-external/rootfs-overlay/usr/libexec/ga-enroll"
BAKED_CONF="$SCRIPT_DIR/../../../buildroot-external/rootfs-overlay/etc/ga-services.conf"
PUB="$SCRIPT_DIR/../../../buildroot-external/rootfs-overlay/usr/libexec/ga-share-publish"
GMF="$SCRIPT_DIR/../../../buildroot-external/rootfs-overlay/usr/libexec/ga-gm-host-fleet"
GMR="$SCRIPT_DIR/../../../buildroot-external/rootfs-overlay/usr/libexec/ga-gm-host-release"

run_test "ENV-FE-00" "script + baked conf + publish helper present" \
  "test -x '$ENROLL' && test -f '$BAKED_CONF' && test -x '$PUB'"
command -v jq >/dev/null 2>&1 || { echo "jq missing — cannot run"; suite_end; exit 2; }

W="$(mktemp -d 2>/dev/null || echo /tmp/enroll_env_$$)"
mkdir -p "$W/bin" "$W/share" "$W/stage"

# stub getent: the host resolves the fleet name to a mesh address (/etc/hosts on a device)
cat > "$W/bin/getent" <<'STUB'
#!/bin/sh
echo "198.51.100.9 fleet.greenautarky.com"
STUB
chmod +x "$W/bin/getent"

# stub curl: record the payload, answer like the fleet-manager
cat > "$W/bin/curl" <<'STUB'
#!/bin/sh
# record the -d payload (last arg after -d) and the URL
prev=""; payload=""; url=""
for a in "$@"; do
  [ "$prev" = "-d" ] && payload="$a"
  case "$a" in http*) url="$a" ;; esac
  prev="$a"
done
printf '%s\n' "$payload" >> "${CURL_LOG}"
printf '%s\n' "$url" >> "${CURL_LOG}.url"
if [ -n "${MOCK_REJECT_FLEET_ENV:-}" ] && printf '%s' "$payload" | grep -q '"fleet_env"'; then
  exit 22   # curl -f exit code on HTTP >=400 — an fm predating ADR-0027 D4 answers 422
fi
if [ -n "${MOCK_NO_REGISTRIES:-}" ]; then
  printf '{"status":"pending","provisional_id":"kibu-test","enroll_count":1}'
else
  printf '{"status":"pending","provisional_id":"kibu-test","enroll_count":1,"registries":{"ghcr.io":{"username":"u","password":"p"}}}'
fi
STUB
chmod +x "$W/bin/curl"

# stub ip: the CI runner has no wt0. Default = the device has a mesh address;
# MOCK_WT0=none = wt0 has no address yet (Odoo #2005).
cat > "$W/bin/ip" <<'STUB'
#!/bin/sh
[ "${MOCK_WT0:-198.51.100.7}" = none ] && exit 0
echo "5: wt0    inet ${MOCK_WT0:-198.51.100.7}/32 scope global wt0\       valid_lft forever preferred_lft forever"
STUB
chmod +x "$W/bin/ip"

# a baked conf: the real one, so the default really is "absent"
run_enroll() {   # run_enroll <override-file-or-empty> <logname>
  _ovr="$1"; _log="$W/$2.log"; : > "$_log"; : > "$_log.url"
  CURL_LOG="$_log" PATH="$W/bin:$PATH" MOCK_REJECT_FLEET_ENV="${MOCK_REJECT_FLEET_ENV:-}" \
  MOCK_NO_REGISTRIES="${MOCK_NO_REGISTRIES:-}" MOCK_WT0="${MOCK_WT0:-}" \
  GA_ENROLL_CONF_DEFAULT="$BAKED_CONF" GA_ENROLL_CONF_OVERRIDE="${_ovr:-$W/no-such-override}" \
  GA_ENROLL_CREDS_FILE="$W/ghcr-creds.json" GA_ENROLL_STATE_FILE="$W/share/ga-enroll-state.json" \
  GA_ENROLL_NB_ENV="$W/no-nb-env" GA_ENROLL_HA_UUID_STORE="$W/no-uuid" \
  GA_SHARE_PUBLISH="$PUB" GA_SHARE_STAGE_DIR="$W/stage" \
  GA_ENROLL_ENDPOINT_FILE="$W/endpoint.json" GA_GM_HOST_FLEET="$GMF" GA_GM_DATA_DIR="$W/gmdata" \
  GA_BOARD_CONF="${BOARD_CONF:-$W/no-board}" GA_ENROLL_REFUSED_FILE="$W/share/ga-enroll-refused.json" \
  GA_ENROLL_SSH_POSTURE="${SSH_POSTURE_STUB:-$W/no-posture}" GA_ENROLL_SSH_HOST_PUB="${SSH_HOST_PUB:-$W/no-host-pub}" \
  sh "$ENROLL" > "$W/$2.out" 2>&1
  echo $? > "$W/$2.rc"
}

# --- ENV-FE-01: absent → prod ---------------------------------------------------
run_enroll "" absent
run_test "ENV-FE-01" "absent GA_FLEET_ENV → payload fleet_env=prod (absent means production)" \
  "[ \"\$(cat '$W/absent.rc')\" = 0 ] && [ \"\$(jq -r .fleet_env '$W/absent.log')\" = prod ]"

# --- ENV-FE-02: override staging -------------------------------------------------
printf 'GA_FLEET_HOST=fleet.greenautarky.com\nGA_FLEET_PORT=8091\nGA_FLEET_ENV=staging\n' > "$W/override-staging.conf"
run_enroll "$W/override-staging.conf" staging
run_test "ENV-FE-02" "override GA_FLEET_ENV=staging → payload fleet_env=staging, URL on :8091" \
  "[ \"\$(cat '$W/staging.rc')\" = 0 ] && [ \"\$(jq -r .fleet_env '$W/staging.log')\" = staging ] && grep -q ':8091/api/enroll' '$W/staging.log.url'"

# --- ENV-FE-03: bridge carries it ----------------------------------------------
run_test "ENV-FE-03" "bridge state file carries fleet_env=staging next to ga_env" \
  "[ \"\$(jq -r .fleet_env '$W/share/ga-enroll-state.json')\" = staging ] && jq -e 'has(\"ga_env\")' '$W/share/ga-enroll-state.json' >/dev/null"

# --- ENV-FE-04/05: garbage is refused before any request ------------------------
printf 'GA_FLEET_HOST=fleet.greenautarky.com\nGA_FLEET_PORT=8091\nGA_FLEET_ENV=production\n' > "$W/override-bad.conf"
run_enroll "$W/override-bad.conf" bad
run_test "ENV-FE-04" "GA_FLEET_ENV=production (typo) → exit 1 and NO request made" \
  "[ \"\$(cat '$W/bad.rc')\" = 1 ] && [ ! -s '$W/bad.log' ]"
run_test "ENV-FE-05" "…and the error names the value and the override file" \
  "grep -q \"GA_FLEET_ENV='production'\" '$W/bad.out' && grep -q 'override-bad.conf' '$W/bad.out'"

# --- ENV-FE-06: the baked file does not set it -----------------------------------
run_test "ENV-FE-06" "baked ga-services.conf does not set GA_FLEET_ENV (absent = prod by construction)" \
  "! grep -qE '^[[:space:]]*GA_FLEET_ENV=' '$BAKED_CONF'"

# --- ENV-FE-07/08: an fm predating ADR-0027 D4 rejects fleet_env (HTTP 422) →
#     the device retries WITHOUT fleet_env and still enrols (#986 forward-compat).
#     RED against the pre-fix script (first curl 422 -> die -> rc!=0). --------------
MOCK_REJECT_FLEET_ENV=1 run_enroll "" reject422
run_test "ENV-FE-07" "422 on fleet_env -> retry without it -> enrols (rc=0, two attempts)" \
  "[ \"\$(cat '$W/reject422.rc')\" = 0 ] && [ \"\$(wc -l < '$W/reject422.log')\" -ge 2 ]"
run_test "ENV-FE-08" "first attempt carried fleet_env; the retry dropped it (pre-D4 shape)" \
  "[ \"\$(sed -n '1p' '$W/reject422.log' | jq -r 'has(\"fleet_env\")')\" = true ] && [ \"\$(sed -n '2p' '$W/reject422.log' | jq -r 'has(\"fleet_env\")')\" = false ]"

# --- ENV-FE-09/10: the override LAYERS, it does not replace ---------------------
# The shape a human writes. Until 2026-09-20 ga-enroll did
#   if [ -f override ]; then . override; else . default; fi
# so a file containing only GA_FLEET_ENV=staging left GA_FLEET_HOST unset and the
# script exited 0 with "enrollment disabled on this image" — no error, no retry,
# no fleet row. The device simply never enrolled again. This suite could not see
# it because ENV-FE-02's fixture writes a COMPLETE override; the partial one is
# what the migration runbook's reader actually produces.
printf 'GA_FLEET_ENV=staging\n' > "$W/override-partial.conf"
run_enroll "$W/override-partial.conf" partial
run_test "ENV-FE-09" "a partial override (only GA_FLEET_ENV) still enrols and declares staging" \
  "[ \"\$(cat '$W/partial.rc')\" = 0 ] && [ \"\$(jq -r .fleet_env '$W/partial.log')\" = staging ]"
run_test "ENV-FE-10" "…and keeps the BAKED host, so the request still has a destination" \
  "grep -q 'fleet.greenautarky.com' '$W/partial.log.url'"

# --- ENV-FE-11: the one remaining skip must be loud -----------------------------
# With layering, an unset GA_FLEET_HOST means BOTH files lack it — a broken image,
# not a configuration choice. It still exits 0 (an image may legitimately ship
# without enrolment) but it must SAY so: a fallback nobody can see is how a device
# goes missing for weeks (working-method rule 44).
printf '# deliberately empty\n' > "$W/empty-default.conf"
CURL_LOG="$W/loud.log" PATH="$W/bin:$PATH" \
  GA_ENROLL_CONF_DEFAULT="$W/empty-default.conf" \
  GA_ENROLL_CONF_OVERRIDE="$W/no-such-override" \
  GA_ENROLL_CREDS_FILE="$W/ghcr-creds.json" \
  GA_ENROLL_STATE_FILE="$W/share/ga-enroll-state2.json" \
  GA_ENROLL_NB_ENV="$W/no-nb-env" GA_ENROLL_HA_UUID_STORE="$W/no-uuid" \
  GA_SHARE_PUBLISH="$PUB" GA_SHARE_STAGE_DIR="$W/stage" \
  sh "$ENROLL" > "$W/loud.out" 2>&1
run_test "ENV-FE-11" "no GA_FLEET_HOST anywhere → WARNING naming the consequence, not an info line" \
  "grep -qi 'WARNING' '$W/loud.out' && grep -q 'NEVER enrol' '$W/loud.out'"

# --- ENV-FE-12/13: the SSH host public key rides in the bridge (ADR-0019 s2) ---
# Only on the certificate plane; the pre-cut population is left as it is.
printf 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIHostKeyFixtureHostKeyFixtureHostKeyFix root@kibu\n' > "$W/host.pub"
printf '#!/bin/sh\necho ca\n' > "$W/posture-ca"; printf '#!/bin/sh\necho shared\n' > "$W/posture-shared"
chmod +x "$W/posture-ca" "$W/posture-shared"
SSH_POSTURE_STUB="$W/posture-ca" SSH_HOST_PUB="$W/host.pub" run_enroll "" hk-ca
run_test "ENV-FE-12" "certificate plane → bridge carries ssh_host_key as '<type> <base64>' (no comment)" \
  "[ \"\$(cat '$W/hk-ca.rc')\" = 0 ] && [ \"\$(jq -r .ssh_host_key '$W/share/ga-enroll-state.json')\" = 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIHostKeyFixtureHostKeyFixtureHostKeyFix' ]"
SSH_POSTURE_STUB="$W/posture-shared" SSH_HOST_PUB="$W/host.pub" run_enroll "" hk-shared
run_test "ENV-FE-13" "shared plane → ssh_host_key empty (nothing new pushed at the pre-cut fleet)" \
  "[ \"\$(cat '$W/hk-shared.rc')\" = 0 ] && [ \"\$(jq -r .ssh_host_key '$W/share/ga-enroll-state.json')\" = '' ]"

# --- ENV-FE-14..21: DSGW must not default into PROD (Odoo #1700) ----------------
# The board file is the REAL shipped DSGW overlay file, never a copy (a copy would
# stay green while the real one rots).
DSGW_CONF="$SCRIPT_DIR/../../../buildroot-dsgw210/board/dusun/dsgw210/rootfs-overlay/usr/share/ga-board.conf"
run_test "ENV-FE-14" "DSGW board file present and declares GA_FLEET_ENV_REQUIRED=1" \
  "grep -qE '^: \"\\$\{GA_FLEET_ENV_REQUIRED:=1\}\"' '$DSGW_CONF'"
rm -f "$W/share/ga-enroll-refused.json"
BOARD_CONF="$DSGW_CONF" run_enroll "" dsgw-noseed
run_test "ENV-FE-15" "DSGW + no seed -> exit 1 and NO request made (must-refuse)" \
  "[ \"\$(cat '$W/dsgw-noseed.rc')\" = 1 ] && [ ! -s '$W/dsgw-noseed.log' ]"
run_test "ENV-FE-16" "…and the journal error names the missing seed and the override file" \
  "grep -q 'FLEET ENV SEED MISSING' '$W/dsgw-noseed.out' && grep -q 'GA_FLEET_ENV=staging' '$W/dsgw-noseed.out' && grep -q 'no-such-override' '$W/dsgw-noseed.out'"
run_test "ENV-FE-17" "…and a status file the device can surface says refused/fleet_env_seed_missing" \
  "[ \"\$(jq -r '.status+\"/\"+.reason' '$W/share/ga-enroll-refused.json')\" = refused/fleet_env_seed_missing ]"
printf 'GA_FLEET_ENV=\n' > "$W/override-empty.conf"
BOARD_CONF="$DSGW_CONF" run_enroll "$W/override-empty.conf" dsgw-empty
run_test "ENV-FE-18" "DSGW + EMPTY GA_FLEET_ENV= -> refused too" \
  "[ \"\$(cat '$W/dsgw-empty.rc')\" = 1 ] && [ ! -s '$W/dsgw-empty.log' ] && grep -q 'FLEET ENV SEED MISSING' '$W/dsgw-empty.out'"
BOARD_CONF="$DSGW_CONF" run_enroll "$W/override-staging.conf" dsgw-staging
run_test "ENV-FE-19" "DSGW + staging seed -> enrols as staging (must-pass); stale refusal status cleared" \
  "[ \"\$(cat '$W/dsgw-staging.rc')\" = 0 ] && [ \"\$(jq -r .fleet_env '$W/dsgw-staging.log')\" = staging ] && [ ! -e '$W/share/ga-enroll-refused.json' ]"
printf 'GA_FLEET_ENV=prod\n' > "$W/override-prod.conf"
BOARD_CONF="$DSGW_CONF" run_enroll "$W/override-prod.conf" dsgw-prod
run_test "ENV-FE-20" "DSGW + EXPLICIT prod seed -> enrols as prod (the pilot path, must-pass)" \
  "[ \"\$(cat '$W/dsgw-prod.rc')\" = 0 ] && [ \"\$(jq -r .fleet_env '$W/dsgw-prod.log')\" = prod ]"
run_enroll "" ihost-noseed
run_test "ENV-FE-21" "iHost (no board file) + no seed -> prod exactly as before (must-pass, field behaviour)" \
  "[ \"\$(cat '$W/ihost-noseed.rc')\" = 0 ] && [ \"\$(jq -r .fleet_env '$W/ihost-noseed.log')\" = prod ] && [ ! -e '$W/share/ga-enroll-refused.json' ]"

# --- ENV-RT-01..07: an INCOMPLETE enrolment must exit non-zero (Odoo #2005) ----
# The unit is Type=oneshot + Restart=on-failure: only a non-zero exit retries.
# Before the fix, "no wt0 address" and "no registries" were warnings + exit 0, so
# a fresh device stalled until reboot. Bridge state must still be written.
rm -f "$W/ghcr-creds.json" "$W/share/ga-enroll-state.json"
MOCK_WT0=none run_enroll "" rt-noip
run_test "ENV-RT-01" "wt0 has no address -> exit 1 (unit retries), not 0" \
  "[ \"\$(cat '$W/rt-noip.rc')\" = 1 ] && grep -q 'incomplete (no-netbird-ip' '$W/rt-noip.out'"
run_test "ENV-RT-02" "...but the enrol request and the bridge state were still made/written" \
  "[ -s '$W/rt-noip.log' ] && [ \"\$(jq -r .netbird_ip '$W/rt-noip.log')\" = '' ] && [ -s '$W/share/ga-enroll-state.json' ]"
rm -f "$W/ghcr-creds.json"
MOCK_NO_REGISTRIES=1 run_enroll "" rt-noreg
run_test "ENV-RT-03" "no registries in the response AND no creds file -> exit 1" \
  "[ \"\$(cat '$W/rt-noreg.rc')\" = 1 ] && grep -q 'no-registries' '$W/rt-noreg.out'"
printf '{"ghcr.io":{"username":"u","password":"old"}}\n' > "$W/ghcr-creds.json"
MOCK_NO_REGISTRIES=1 run_enroll "" rt-noreg-have
run_test "ENV-RT-04" "no registries but a creds file already exists -> exit 0 (must-pass, creds untouched)" \
  "[ \"\$(cat '$W/rt-noreg-have.rc')\" = 0 ] && grep -q old '$W/ghcr-creds.json'"
rm -f "$W/ghcr-creds.json"
run_enroll "" rt-ok
run_test "ENV-RT-05" "mesh IP present + registries delivered -> exit 0 and creds written (must-pass)" \
  "[ \"\$(cat '$W/rt-ok.rc')\" = 0 ] && [ -s '$W/ghcr-creds.json' ] && [ \"\$(jq -r .netbird_ip '$W/rt-ok.log')\" = 198.51.100.7 ]"
UNIT="$SCRIPT_DIR/../../../buildroot-external/rootfs-overlay/usr/lib/systemd/system/ga-enroll.service"
run_test "ENV-RT-06" "unit (read LIVE): Restart=on-failure, RestartSec 1..300 s, no start-limit knobs that stop it for good" \
  "grep -qx 'Restart=on-failure' '$UNIT' && s=\$(sed -n 's/^RestartSec=\\([0-9]*\\)s\$/\\1/p' '$UNIT') && [ -n \"\$s\" ] && [ \"\$s\" -ge 1 ] && [ \"\$s\" -le 300 ] && ! grep -qE '^StartLimit|^Restart=(no|always)' '$UNIT'"

# --- ENV-EP: the endpoint reaches ga_manager through its own data directory ---
# Before: ga_manager read fleet_url / fleet_url_ip ONLY from /share/ga-enroll-state.json,
# which every share:rw add-on can rewrite. After: ga-enroll also writes a root-only record
# and ga-gm-host-fleet publishes it into the add-on's data directory.
rm -rf "$W/gmdata"; rm -f "$W/endpoint.json" "$W/ghcr-creds.json"
run_enroll "" ep-nodir
run_test "ENV-EP-01" "enrol writes the root-only endpoint record (mode 0600) with exactly hw_serial/fleet_url/fleet_url_ip" \
  "[ \"\$(cat '$W/ep-nodir.rc')\" = 0 ] && [ \"\$(stat -c %a '$W/endpoint.json')\" = 600 ] && [ \"\$(jq -S -c 'keys' '$W/endpoint.json')\" = '[\"fleet_url\",\"fleet_url_ip\",\"hw_serial\"]' ] && [ \"\$(jq -r .fleet_url_ip '$W/endpoint.json')\" = 'http://198.51.100.9:8090' ]"
run_test "ENV-EP-02" "fresh device: no ga_manager data dir yet -> enrol still exits 0 and writes nothing there" \
  "[ ! -e '$W/gmdata' ]"
mkdir -p "$W/gmdata"
GA_GM_DATA_DIR="$W/gmdata" GA_ENROLL_ENDPOINT_FILE="$W/endpoint.json" GA_SHARE_PUBLISH="$PUB" GA_SHARE_STAGE_DIR="$W/stage" sh "$GMF" >"$W/ep-pub.out" 2>&1
echo $? > "$W/ep-pub.rc"
run_test "ENV-EP-03" "directory appears later -> ga-gm-host-fleet publishes the endpoint there" \
  "[ \"\$(cat '$W/ep-pub.rc')\" = 0 ] && [ \"\$(jq -r .fleet_url_ip '$W/gmdata/ga-host-fleet.json')\" = 'http://198.51.100.9:8090' ] && [ \"\$(jq -r .hw_serial '$W/gmdata/ga-host-fleet.json')\" = \"\$(jq -r .hw_serial '$W/endpoint.json')\" ]"
run_test "ENV-EP-04" "the published file carries no secret-shaped field" \
  "[ -s '$W/gmdata/ga-host-fleet.json' ] && ! jq -e 'keys[] | select(test(\"token|pass|secret|key\"; \"i\"))' '$W/gmdata/ga-host-fleet.json' >/dev/null 2>&1"
rm -f "$W/gmdata/ga-host-fleet.json"; ln -s "$W/victim" "$W/gmdata/ga-host-fleet.json"
GA_GM_DATA_DIR="$W/gmdata" GA_ENROLL_ENDPOINT_FILE="$W/endpoint.json" GA_SHARE_PUBLISH="$PUB" GA_SHARE_STAGE_DIR="$W/stage" sh "$GMF" >/dev/null 2>&1
run_test "ENV-EP-05" "a symlink planted at the target is replaced, never written through" \
  "[ ! -e '$W/victim' ] && [ ! -L '$W/gmdata/ga-host-fleet.json' ] && jq -e .fleet_url '$W/gmdata/ga-host-fleet.json' >/dev/null"
rm -f "$W/gmdata/ga-host-fleet.json"; printf 'not json' > "$W/bad-endpoint.json"
GA_GM_DATA_DIR="$W/gmdata" GA_ENROLL_ENDPOINT_FILE="$W/bad-endpoint.json" GA_SHARE_PUBLISH="$PUB" GA_SHARE_STAGE_DIR="$W/stage" sh "$GMF" >"$W/ep-bad.out" 2>&1
echo $? > "$W/ep-bad.rc"
run_test "ENV-EP-06" "an invalid source record is refused LOUDLY (rc 1, WARNING) and nothing is published" \
  "[ \"\$(cat '$W/ep-bad.rc')\" = 1 ] && grep -q WARNING '$W/ep-bad.out' && [ ! -e '$W/gmdata/ga-host-fleet.json' ]"
GA_GM_DATA_DIR="$W/gmdata" GA_ENROLL_ENDPOINT_FILE="$W/no-such.json" GA_SHARE_PUBLISH="$PUB" GA_SHARE_STAGE_DIR="$W/stage" sh "$GMF" >"$W/ep-none.out" 2>&1
echo $? > "$W/ep-none.rc"
run_test "ENV-EP-07" "no source record yet -> rc 1 with a WARNING, nothing published" \
  "[ \"\$(cat '$W/ep-none.rc')\" = 1 ] && grep -q WARNING '$W/ep-none.out' && [ ! -e '$W/gmdata/ga-host-fleet.json' ]"
# the boot/first-install path: ga-gm-host-release (fired by the .path unit) carries it
rm -f "$W/gmdata/ga-host-fleet.json"; printf 'BOSv1.6.2\n' > "$W/ga-release"
GA_GM_DATA_DIR="$W/gmdata" GA_RELEASE_FILE="$W/ga-release" GA_GM_HOST_FLEET="$GMF" GA_ENROLL_ENDPOINT_FILE="$W/endpoint.json" GA_SHARE_PUBLISH="$PUB" GA_SHARE_STAGE_DIR="$W/stage" sh "$GMR" >/dev/null 2>&1
run_test "ENV-EP-08" "ga-gm-host-release (boot / first install) also publishes the endpoint, next to the release" \
  "jq -e .fleet_url_ip '$W/gmdata/ga-host-fleet.json' >/dev/null && grep -q BOSv1.6.2 '$W/gmdata/ga-host-release'"
run_enroll "" ep-full
run_test "ENV-EP-09" "full enrol with the directory present publishes it in the same run (must-pass)" \
  "[ \"\$(cat '$W/ep-full.rc')\" = 0 ] && jq -e '.fleet_url_ip == \"http://198.51.100.9:8090\"' '$W/gmdata/ga-host-fleet.json' >/dev/null"

# One question to Docker per run: while dockerd is still starting, `docker inspect` blocks until
# the resolver's own timeout (10 s). Two resolver calls ran past the unit's start timeout on the
# first boot after an OS update (seen on a bench device with BOSv1.6.3-rc2, 2026-12-28).
mkdir -p "$W/dkbin" "$W/sup/apps/data/99f1cad4_ga_manager"; : > "$W/dk.calls"
printf '#!/bin/sh\necho "$*" >> "%s/dk.calls"\necho 2026.10.5.6\n' "$W" > "$W/dkbin/docker"; chmod +x "$W/dkbin/docker"
DRL="$SCRIPT_DIR/../../../buildroot-external/rootfs-overlay/usr/libexec/ga-data-root.sh"
env -u GA_GM_DATA_DIR PATH="$W/dkbin:$PATH" GA_SUPERVISOR_DIR="$W/sup" GA_DATA_ROOT_LIB="$DRL" GA_RELEASE_FILE="$W/ga-release" GA_GM_HOST_FLEET="$GMF" GA_ENROLL_ENDPOINT_FILE="$W/endpoint.json" GA_SHARE_PUBLISH="$PUB" GA_SHARE_STAGE_DIR="$W/stage" sh "$GMR" >"$W/dk.out" 2>&1
run_test "ENV-EP-10" "ga-gm-host-release asks Docker for the data root exactly once and still publishes both files" \
  "[ \"\$(grep -c inspect '$W/dk.calls')\" = 1 ] && jq -e .fleet_url '$W/sup/apps/data/99f1cad4_ga_manager/ga-host-fleet.json' >/dev/null && grep -q BOSv1.6.2 '$W/sup/apps/data/99f1cad4_ga_manager/ga-host-release'"
UD="$SCRIPT_DIR/../../../buildroot-external/rootfs-overlay/usr/lib/systemd/system"
for _u in ga-gm-host-release.service ga-gm-host-release-install.service; do
  run_test "ENV-EP-11" "$_u (read LIVE): start timeout at least 20 s above the resolver's own 10 s wait" \
    "grep -q 'timeout 10\"' '$DRL' && s=\$(sed -n 's/^TimeoutStartSec=\\([0-9]*\\)s\$/\\1/p' '$UD/$_u') && [ -n \"\$s\" ] && [ \"\$s\" -ge 30 ]"
done

rm -rf "$W" 2>/dev/null
suite_end
