#!/bin/sh
# Self-test for lib/rc2_checks.sh: the seven device checks that were red on a CORRECT rc2 device (K31,
# 2026-12-11). Host-side. Every check gets the input of the correct device (must PASS) AND the defect it
# was written for (must FLAG); the checks that read a live file read the LIVE file of this tree.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"; . "$HERE/rc2_checks.sh"
ROOT="$(cd "$HERE/../../.." && pwd)"; W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
pass=0; fail=0
ok()  { echo "  PASS  $1"; pass=$((pass+1)); }
bad() { echo "  FAIL  $1"; fail=$((fail+1)); }
yes() { n="$1"; shift; if "$@"; then ok "$n"; else bad "$n"; fi; }
no()  { n="$1"; shift; if "$@"; then bad "$n"; else ok "$n"; fi; }

echo "== JTD-10 LogLevelMax"
yes "5 (what systemd prints for notice)"         ck_loglevel_is_notice 5
yes "notice"                                      ck_loglevel_is_notice notice
for v in info 6 debug 7 -1 "" warning 4; do no "MUST-FLAG '$v' (not capped at notice)" ck_loglevel_is_notice "$v"; done
# the live unit still says notice (the value the test compares)
grep -qx 'LogLevelMax=notice' "$ROOT/buildroot-external/rootfs-overlay/usr/lib/systemd/system/ga-journal-trail.service" && ok "live unit file: LogLevelMax=notice" || bad "live unit file lost LogLevelMax=notice"

echo "== PSD-01 ramoops line"
export GA_SYS_MODULE="$W/nosys"   # the host's own /sys/module must not answer for the fixtures
G='[    0.661809] ramoops: using 0x100000@0x30000000, ecc: 16'
yes "good line"                                   ck_ramoops_window_ok "$G"
no  "MUST-FLAG 2 MiB region"                      ck_ramoops_window_ok '[    0.6] ramoops: using 0x200000@0x30000000, ecc: 16'
no  "MUST-FLAG base below the window"             ck_ramoops_window_ok '[    0.6] ramoops: using 0x100000@0x08000000, ecc: 16'
no  "MUST-FLAG region ends above the window"      ck_ramoops_window_ok '[    0.6] ramoops: using 0x100000@0x37f80000, ecc: 16'
no  "MUST-FLAG no line"                           ck_ramoops_window_ok ''
ck_kernel_log() { echo '[ 1800.1] kernel: rockchip-pinctrl pinctrl: unsupported pinctrl type'; }   # dmesg ring rolled, journal gone too
[ -z "$(ck_ramoops_line)" ] && ok "MUST-FLAG source: no 'ramoops: using' line anywhere gives no line" || bad "invented a line"
ck_kernel_log() { echo '[ 1800.1] kernel: rockchip-pinctrl pinctrl: unsupported pinctrl type'; echo "$G"; }  # dmesg rolled, journal kept it
yes "line survives in the journal when dmesg rolled (the rc2 case)" ck_ramoops_window_ok "$(ck_ramoops_line)"

# sysfs: what a device with days of uptime still has (boot lines gone from dmesg and journal)
ck_kernel_log() { echo '[99999.1] nothing about ramoops'; }
S="$W/sys/module"; mkdir -p "$S/pstore/parameters" "$S/ramoops/parameters"
sysfs() { echo "$1" > "$S/pstore/parameters/backend"; echo "$2" > "$S/ramoops/parameters/mem_address"; echo "$3" > "$S/ramoops/parameters/mem_size"; }
psd() { GA_SYS_MODULE="$S"; ck_ramoops_window_ok "$(ck_ramoops_line)"; }
sysfs ramoops 805306368 1048576;   yes "sysfs alone, no log line (the long-uptime case)" psd
sysfs '(null)' 805306368 1048576;  no  "MUST-FLAG no pstore backend registered" psd
sysfs ramoops 0 0;                 no  "MUST-FLAG ramoops loaded but probed no region" psd
sysfs ramoops 805306368 2097152;   no  "MUST-FLAG sysfs says 2 MiB" psd
sysfs ramoops 134217728 1048576;   no  "MUST-FLAG sysfs says a base below the window" psd
GA_SYS_MODULE="$W/nosys"

echo "== CFG-40 env-builder reads the cred sidecar from the pinned dir"
F="$ROOT/buildroot-external/package/fluent-bit-config/ga-fluent-bit-env"
[ -s "$F" ] || { echo "FATAL: $F missing"; exit 2; }
yes "live env-builder" ck_env_builder_cred "$F"
mut() { sed "$2" "$F" > "$W/$1"; cmp -s "$F" "$W/$1" && { bad "mutant $1 equals the live script (dead fixture)"; return; }; no "MUST-FLAG $3" ck_env_builder_cred "$W/$1"; }
mut m-slug   's/^GM_SLUG=99f1cad4_ga_manager$/GM_SLUG=99f1cad4_other_addon/' "another add-on's data dir"
mut m-name   's/^CRED_NAME=ga-fleet-loki.yaml$/CRED_NAME=ga-fleet-other.yaml/' "another sidecar name"
mut m-nogm   's/c="$(gm_dir)\/$CRED_NAME"/c="\/mnt\/data\/x\/$CRED_NAME"/' "a path that does not use the pinned dir"
mut m-glob   's/c="$(gm_dir)\/$CRED_NAME"/for c in "$(ga_data_root)"\/*_ga_manager\/$CRED_NAME; do :; done/' "the glob over *_ga_manager is back"

echo "== FW-61 mesh audit table"
N="$HERE/fixtures/nft_ga_mesh_audit_k31_netbird.txt"   # verbatim `nft list table inet ga_mesh_audit` of K31, BOSv1.6.3-rc2, 2026-12-11 (netbird 0.80.0 wrote the two accept rules)
yes "K31 listing with netbird's accept rules" sh -c ". '$HERE/rc2_checks.sh'; ck_audit_no_drop < '$N'"
t() { sh -c ". '$HERE/rc2_checks.sh'; ck_audit_no_drop"; }
no  "MUST-FLAG an absent table (empty text)"       sh -c ". '$HERE/rc2_checks.sh'; printf '' | ck_audit_no_drop"
sed 's/oifname "wt0" ct state established,related counter packets 308 bytes 314433 accept/iifname "wt0" tcp dport 22222 counter drop/' "$N" > "$W/drop.txt"
no  "MUST-FLAG a drop rule"                        sh -c ". '$HERE/rc2_checks.sh'; ck_audit_no_drop < '$W/drop.txt'"
sed 's/ct state established,related counter packets 308 bytes 314433 accept/ct state invalid counter reject/' "$N" > "$W/rej.txt"
no  "MUST-FLAG a reject rule"                      sh -c ". '$HERE/rc2_checks.sh'; ck_audit_no_drop < '$W/rej.txt'"
sed '0,/policy accept;/s//policy drop;/' "$N" > "$W/pol.txt"
no  "MUST-FLAG a chain with policy drop"           sh -c ". '$HERE/rc2_checks.sh'; ck_audit_no_drop < '$W/pol.txt'"
sed 's/counter name "routed_total"/counter name "routed_total" jump other/' "$N" > "$W/jmp.txt"
no  "MUST-FLAG a jump"                             sh -c ". '$HERE/rc2_checks.sh'; ck_audit_no_drop < '$W/jmp.txt'"
sed 's/iifname "wt0" ct state new ct status ! dnat counter name "routed_total"/iifname "wt0" tcp dport 22 counter packets 1 bytes 2 accept/' "$N" > "$W/acc.txt"
no  "MUST-FLAG an accept that is not netbird's shape (other match)" sh -c ". '$HERE/rc2_checks.sh'; ck_audit_no_drop < '$W/acc.txt'"
sed 's/iifname "wt0" ct state new ct status ! dnat counter name "routed_total"/iifname "eth0" counter packets 286 bytes 20187 accept/' "$N" > "$W/acc2.txt"
no  "MUST-FLAG an accept on another interface"      sh -c ". '$HERE/rc2_checks.sh'; ck_audit_no_drop < '$W/acc2.txt'"
sed 's/iifname "wt0" ct state new ct status ! dnat counter name "routed_total"/iifname "wt0" counter packets 286 bytes 20187 redirect to :8080/' "$N" > "$W/dnat.txt"
no  "MUST-FLAG a redirect"                             sh -c ". '$HERE/rc2_checks.sh'; ck_audit_no_drop < '$W/dnat.txt'"

echo "== OWN-08 the timer must not activate the dongle connection"
REAL='ga-openstick: Scanning for OpenStick WiFi...
ga-openstick: No OpenStick WiFi found - cooldown 300s
ga-openstick-autoconnect.service: Deactivated successfully.
Finished Scan for OpenStick WiFi and create persistent connection.
ga-openstick-autoconnect.service: Consumed 1.475s CPU time, 3.1M memory peak.'
no  "the real quiet journal of K31 (Deactivated successfully) is not an activation" sh -c ". '$HERE/rc2_checks.sh'; printf '%s\n' '$REAL' | ck_unit_log_activation"
yes "MUST-FLAG nmcli: Connection successfully activated"  sh -c ". '$HERE/rc2_checks.sh'; { printf '%s\n' '$REAL'; echo 'Connection successfully activated (D-Bus active path: /org/freedesktop/NetworkManager/ActiveConnection/7)'; } | ck_unit_log_activation"
yes "MUST-FLAG a script line 'activated openstick-auto'"  sh -c ". '$HERE/rc2_checks.sh'; { printf '%s\n' '$REAL'; echo 'ga-openstick: activated openstick-auto'; } | ck_unit_log_activation"
NM="<info>  [1796995036.2713] device (wlan0): Activation: starting connection 'GreenAutarky-Install' (9ae06d30)"
no  "NM journal: another connection is not ours"           sh -c ". '$HERE/rc2_checks.sh'; printf '%s\n' \"$NM\" | ck_nm_activated openstick-auto"
yes "MUST-FLAG NM journal: starting connection 'openstick-auto'" sh -c ". '$HERE/rc2_checks.sh'; echo \"<info>  [1.2] device (wlan0): Activation: starting connection 'openstick-auto' (u)\" | ck_nm_activated openstick-auto"

echo "== EWD-05 a live probe may flicker once"
CNT="$W/cnt"; echo 0 > "$CNT"
flaky() { n=$(($(cat "$CNT") + 1)); echo $n > "$CNT"; [ "$n" -ge 2 ]; }
yes "true on the second try passes"               ck_eventually 3 0 flaky
echo 0 > "$CNT"; never() { n=$(($(cat "$CNT") + 1)); echo $n > "$CNT"; false; }
no  "MUST-FLAG a dead alternative (false every try)" ck_eventually 3 0 never
[ "$(cat "$CNT")" = 3 ] && ok "...and it really tried 3 times" || bad "tries: $(cat "$CNT")"
yes "true at once" ck_eventually 3 0 true

echo "== wiring: the suites use the checks"
for p in "journal_trail_device:ck_loglevel_is_notice" "pstore_device:ck_ramoops_line" "config_verify:ck_env_builder_cred" "firewall:ck_audit_no_drop" "uplink_one_owner_device:ck_unit_log_activation" "ethernet_withdraw_device:ck_eventually"; do
  s="${p%%:*}"; f="${p#*:}"
  grep -q "$f" "$HERE/../$s/test.sh" && grep -q 'rc2_checks.sh' "$HERE/../$s/test.sh" && ok "$s uses $f" || bad "$s does not use $f"
done
echo "--- $pass ok, $fail failed ---"
[ "$fail" = 0 ] && [ "$pass" -ge 40 ]
