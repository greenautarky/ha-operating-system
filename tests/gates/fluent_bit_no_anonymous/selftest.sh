#!/bin/bash
# fluent_bit_no_anonymous/selftest.sh - logs leave the device only with a per-device Loki credential.
# Runs the LIVE ga-fluent-bit-env against a fake data root and reads the LIVE unit files:
#   no or incomplete credential  -> --check fails (the units do not start), a written env file
#                                   points nowhere reachable; complete -> --check passes, env carries it
#   both units: ExecCondition before ExecStartPre, no anonymous/:3100 default anywhere;
#   the credential timer is installed and enabled.
# GA_FLB_REPO points it at another tree (red proof). Zero checks = FAIL.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"; ROOT="${GA_FLB_REPO:-$(cd "$HERE/../../.." && pwd)}"
ENVSCRIPT="$ROOT/buildroot-external/package/fluent-bit-config/ga-fluent-bit-env"
U1="$ROOT/buildroot-external/package/fluent-bit-config/fluent-bit.service"
U0="$ROOT/buildroot-external/rootfs-overlay/etc/systemd/system/fluent-bit-tier0.service"
SD="$ROOT/buildroot-external/rootfs-overlay/etc/systemd/system"
W="$(mktemp -d "${TMPDIR:-/tmp}/flb-XXXXXX")"; trap 'rm -rf "$W"' EXIT
ran=0; bad=0
ok() { ran=$((ran+1)); echo "  ok    $1"; }
no() { ran=$((ran+1)); bad=$((bad+1)); echo "  FAIL  $1"; }
chk() { if eval "$2"; then ok "$1"; else no "$1"; fi; }

mkdir -p "$W/bin" "$W/root/99f1cad4_ga_manager"
printf '#!/bin/sh\nexit 0\n' > "$W/bin/sleep"; printf '#!/bin/sh\necho "$*" >> "%s/logger.log"\n' "$W" > "$W/bin/logger"; chmod +x "$W/bin/"*
printf 'ga_data_root() { echo "%s/root"; }\n' "$W" > "$W/dataroot.sh"
CRED="$W/root/99f1cad4_ga_manager/ga-fleet-loki.yaml"
run() {  # run <mode...> -> rc in RC, env file in $W/fb/env
  rm -rf "$W/fb"
  env PATH="$W/bin:$PATH" GA_FLUENT_BIT_DIR="$W/fb" GA_DATA_ROOT_LIB="$W/dataroot.sh" GA_TELEMETRY_ENV_BIN=/bin/false \
    GA_TELEMETRY_ENV_BRIDGE="$W/none/x.json" GA_FLB_NOCRED_MARK="${MARK:-$W/mark}" sh "$ENVSCRIPT" "$@" > "$W/out" 2>&1; RC=$?
}
envval() { sed -n "s/^$1=//p" "$W/fb/env" 2>/dev/null; }
full() { printf 'host: logs.example.test\nport: 3101\nusername: dev_X\npassword: p-1\ntenant: X\n' > "$CRED"; }

[ -f "$ENVSCRIPT" ] || { echo "FAIL: $ENVSCRIPT missing"; exit 1; }
echo "== no credential"
rm -f "$CRED"; run --check; chk "--check refuses without a credential" '[ "$RC" != 0 ]'
run; chk "write: env file points at an unreachable endpoint" '[ "$(envval LOKI_HOST)" = 127.0.0.1 ] && [ "$(envval LOKI_PORT)" = 9 ]'
chk "write: no anonymous user and no :3100 in the env file" '! grep -qiE "anonymous|=3100$" "$W/fb/env"'
echo "== loud without a credential (Odoo #2126)"
rm -f "$CRED" "$W/mark"; run --check
chk "no credential: a WARNING is written to stderr/journal" 'grep -q "WARNING: .*sends NO logs" "$W/out"'
chk "no credential: the journal entry is priority daemon.warning" 'grep -q -- "-p daemon.warning .*sends NO logs" "$W/logger.log"'
run --check; chk "no credential: second run in the same boot does not repeat the warning" '! grep -q "sends NO logs" "$W/out"'
full; run --check; chk "credential present: warning marker cleared" '[ ! -e "$W/mark" ]'
rm -f "$CRED"; ln -sfn /proc/nonexistent/x "$W/dangle"; MARK="$W/dangle" run; 
chk "no credential: an unwritable marker path does not abort the env build" '[ "$RC" = 0 ] && [ "$(envval LOKI_HOST)" = 127.0.0.1 ]'
echo "== incomplete credential"
printf 'host: logs.example.test\nport: 3101\nusername: dev_X\n' > "$CRED"; run --check; chk "--check refuses an incomplete credential" '[ "$RC" != 0 ]'
run; chk "write with an incomplete credential sends nowhere" '[ "$(envval LOKI_HOST)" = 127.0.0.1 ]'
echo "== complete credential"
full; run --check; chk "--check passes with a complete credential" '[ "$RC" = 0 ]'
run; chk "write: the env file carries the credential" '[ "$(envval LOKI_HOST)" = logs.example.test ] && [ "$(envval LOKI_USER)" = dev_X ] && [ "$(envval LOKI_PORT)" = 3101 ]'
chk "write exits 0" '[ "$RC" = 0 ]'
echo "== units"
for u in "$U1" "$U0"; do n=$(basename "$u")
  chk "$n: ExecCondition runs the credential check" 'grep -qx "ExecCondition=/usr/libexec/ga-fluent-bit-env --check" "$u"'
  chk "$n: the check comes before ExecStartPre" '[ "$(grep -n "^ExecCondition=" "$u" | cut -d: -f1)" -lt "$(grep -n "^ExecStartPre=" "$u" | cut -d: -f1)" ] 2>/dev/null'
  chk "$n: no anonymous or :3100 default" '! grep -E "^Environment=" "$u" | grep -qiE "anonymous|LOKI_PORT=3100"'
done
chk "no anonymous default left in the env script" '! grep -vE "^[[:space:]]*#" "$ENVSCRIPT" | grep -qiE "=anonymous|L_PORT=3100"'
chk "credential timer installed and enabled" '[ -f "$SD/ga-fluent-bit-cred.timer" ] && [ "$(readlink "$SD/timers.target.wants/ga-fluent-bit-cred.timer")" = ../ga-fluent-bit-cred.timer ]'
chk "the timer's service starts both shippers" 'grep -q "systemctl start --no-block fluent-bit-tier0.service fluent-bit.service" "$SD/ga-fluent-bit-cred.service"'
[ "$ran" -ge 15 ] || { echo "FAIL: only $ran checks ran"; exit 1; }
echo "$ran checks, $bad failed"; exit $((bad > 0))
