#!/bin/bash
# root_env_trust/selftest.sh - root-run env builders read ONLY the pinned ga_manager data dir and refuse
# values that could forge a second env line; root readers of the /share bridge read regular files only.
#   (a) no executable line under buildroot-external/ or buildroot-ihost/ carries a glob over the
#       ga_manager slug (comments, tests/ and docs excluded; the pinned ALLOW list below is the only exception)
#   (b) the REAL scripts are driven against fixture data roots (no copies, no stubs of the subject):
#       must-flag : a spoofed other-prefix ga_manager dir only, CR/TAB-injected values, bad host/port,
#                   a symlink / FIFO enroll state, a pre-existing 0644 telegraf env, an SSID that is a regex
#       must-pass : a good credential in the pinned dir yields the expected env at mode 600
# GA_ROOTENV_REPO points it at another tree (red proof). A script that cannot be found, or too few checks = FAIL.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"; ROOT="${GA_ROOTENV_REPO:-$(cd "$HERE/../../.." && pwd)}"
FBENV="$ROOT/buildroot-external/package/fluent-bit-config/ga-fluent-bit-env"
TGENV="$ROOT/buildroot-external/package/telegraf/ga-telegraf-env"
OV="$ROOT/buildroot-external/rootfs-overlay/usr"
export GA_SHARE_READ="$OV/libexec/ga-share-read"   # the reader the scripts under test call
TENV="$OV/libexec/ga-telemetry-env"
SVCLIB="$OV/libexec/ga-services-conf.sh"
LADDER="$OV/sbin/ga-uplink-ladder"
WDOG="$OV/sbin/ga-wifi-watchdog"
# The only files allowed to name the glob in code: the resolver itself (mtime pick between the two
# trees) and two readers outside this change's scope. Pinned constants, not derived from the tree.
ALLOW="buildroot-external/rootfs-overlay/usr/libexec/ga-data-root.sh
buildroot-external/rootfs-overlay/usr/libexec/ga-stage-vendored-components
buildroot-external/rootfs-overlay/usr/libexec/ga-rauc-slots"
W="$(mktemp -d "${TMPDIR:-/tmp}/rootenv-XXXXXX")"; trap 'rm -rf "$W"' EXIT
ran=0; bad=0
ok() { ran=$((ran+1)); echo "  ok    $1"; }
no() { ran=$((ran+1)); bad=$((bad+1)); echo "  FAIL  $1"; }
chk() { if eval "$2"; then ok "$1"; else no "$1"; fi; }
for f in "$FBENV" "$TGENV" "$TENV" "$SVCLIB" "$LADDER" "$WDOG"; do
  [ -f "$f" ] || { echo "FAIL: $f missing"; exit 1; }
done

echo "== (a) no glob over the ga_manager slug in executable lines"
scanned=$(cd "$ROOT" && find buildroot-external buildroot-ihost -type f ! -path '*/tests/*' ! -path '*/docs/*' ! -name '*.md' 2>/dev/null | wc -l)
chk "scan covers files ($scanned)" '[ "$scanned" -gt 100 ]'
hits=$(cd "$ROOT" && grep -rIn -F '*_ga_manager' buildroot-external buildroot-ihost 2>/dev/null \
  | grep -v -e '/tests/' -e '/docs/' -e '\.md:' \
  | grep -vE '^[^:]+:[0-9]+:[[:space:]]*#' | cut -d: -f1 | sort -u)
nglob=0
for h in $hits; do
  if printf '%s\n' "$ALLOW" | grep -qxF "$h"; then continue; fi
  nglob=$((nglob+1)); no "glob over the ga_manager slug in code: $h"
done
chk "no un-allowed glob in code ($nglob)" '[ "$nglob" = 0 ]'

# ---- fixture data root ----
mkdir -p "$W/bin" "$W/root"
printf '#!/bin/sh\nexit 0\n' > "$W/bin/sleep"
printf '#!/bin/sh\necho "$*" >> "%s/logger.log"\n' "$W" > "$W/bin/logger"; chmod +x "$W/bin/"*
printf 'GA_DATA_ROOT_UNRESOLVED=/nonexistent/x\nga_data_root() { echo "%s/root"; }\n' "$W" > "$W/dataroot.sh"
GOOD="$W/root/99f1cad4_ga_manager"; SPOOF="$W/root/aaaaaaaa_ga_manager"
reset() { rm -rf "$W/root" "$W/logger.log"; mkdir -p "$GOOD" "$SPOOF"; }
good_loki() { printf 'host: logs.example.test\nport: 3101\nusername: dev_X\npassword: p-1\ntenant: X\n' > "$1/ga-fleet-loki.yaml"; }
good_influx() { printf 'username: dev_X\npassword: p-1\n' > "$1/ga-fleet-influx.yaml"; }
if [ -e /mnt/data/ga-device-label ]; then echo "FAIL: /mnt/data/ga-device-label exists on this machine - fixture labels cannot be isolated"; exit 1; fi

fb() { rm -rf "$W/fb"; env PATH="$W/bin:$PATH" GA_FLUENT_BIT_DIR="$W/fb" GA_DATA_ROOT_LIB="$W/dataroot.sh" GA_TELEMETRY_ENV_BIN=/bin/false \
  GA_TELEMETRY_ENV_BRIDGE="$W/none/x.json" sh "$FBENV" "$@" > "$W/out" 2> "$W/err"; RC=$?; }
fbval() { sed -n "s/^$1=//p" "$W/fb/env" 2>/dev/null; }
tg() { env PATH="$W/bin:$PATH" GA_TELEGRAF_DIR="$W/tg" GA_DATA_ROOT_LIB="$W/dataroot.sh" GA_TELEMETRY_ENV_BIN=/bin/false \
  sh "$TGENV" > "$W/out" 2> "$W/err"; RC=$?; }
tgval() { sed -n "s/^$1=//p" "$W/tg/env" 2>/dev/null; }
mode() { stat -c %a "$1" 2>/dev/null; }

echo "== fluent-bit: must-pass (good credential in the pinned dir)"
reset; good_loki "$GOOD"; fb --check; chk "--check passes" '[ "$RC" = 0 ]'
fb; chk "env carries the credential" '[ "$(fbval LOKI_HOST)" = logs.example.test ] && [ "$(fbval LOKI_USER)" = dev_X ] && [ "$(fbval LOKI_PORT)" = 3101 ]'
chk "env file mode 600" '[ "$(mode "$W/fb/env")" = 600 ]'
reset; good_loki "$GOOD"; printf '{"device_id": "KIB-SON-12345678"}\n' > "$GOOD/ga-identity.json"; fb
chk "label from the pinned identity file" '[ "$(fbval DEVICE_LABEL)" = KIB-SON-12345678 ]'

echo "== fluent-bit: must-flag"
reset; good_loki "$SPOOF"; fb --check; chk "spoofed prefix dir only: --check refuses (no credential)" '[ "$RC" = 1 ]'
fb; chk "spoofed prefix dir only: nothing is sent (loopback discard)" '[ "$(fbval LOKI_HOST)" = 127.0.0.1 ] && ! grep -q logs.example.test "$W/fb/env"'
reset; printf '{"device_id": "KIB-SON-99999999"}\n' > "$SPOOF/ga-identity.json"; fb
chk "spoofed identity: label stays unknown" '[ "$(fbval DEVICE_LABEL)" = unknown ]'
reset; printf 'host: logs.example.test\nport: 3101\nusername: dev_X\npassword: p\rLOKI_HOST=evil.test\ntenant: X\n' > "$GOOD/ga-fleet-loki.yaml"
fb --check; chk "CR in password: --check refuses" '[ "$RC" = 1 ]'
fb; chk "CR in password: no forged line, nothing sent" '! grep -q evil "$W/fb/env" && [ "$(fbval LOKI_HOST)" = 127.0.0.1 ]'
chk "refusal is loud: stderr WARNING" 'grep -q WARNING "$W/err"'
chk "refusal is loud: journal warning priority" 'grep -q "daemon.warning" "$W/logger.log"'
reset; printf 'host: logs.example.test\nport: 3101\nusername: dev\tX\npassword: p-1\ntenant: X\n' > "$GOOD/ga-fleet-loki.yaml"
fb --check; chk "TAB in user: --check refuses" '[ "$RC" = 1 ]'
for hv in 'a b' 'x;y' 'h/../z' 'h:1'; do
  reset; printf 'host: %s\nport: 3101\nusername: u\npassword: p\ntenant: X\n' "$hv" > "$GOOD/ga-fleet-loki.yaml"
  fb --check; chk "bad host '$hv': --check refuses" '[ "$RC" = 1 ]'
done
for pv in '3101x' '-1' '31 01' '0x1'; do
  reset; printf 'host: logs.example.test\nport: %s\nusername: u\npassword: p\ntenant: X\n' "$pv" > "$GOOD/ga-fleet-loki.yaml"
  fb --check; chk "bad port '$pv': --check refuses" '[ "$RC" = 1 ]'
done
reset; printf '{"device_id": "KIB-SON-1\r2"}\n' > "$GOOD/ga-identity.json"; fb
chk "CR in identity label: refused, label unknown" '[ "$(fbval DEVICE_LABEL)" = unknown ]'
reset; good_loki "$W"; ln -s "$W/ga-fleet-loki.yaml" "$GOOD/ga-fleet-loki.yaml"; fb --check
chk "symlinked credential file: --check refuses" '[ "$RC" = 1 ]'

echo "== telegraf: must-pass"
reset; good_influx "$GOOD"; printf '{"device_id": "KIB-SON-12345678"}\n' > "$GOOD/ga-identity.json"; rm -rf "$W/tg"; mkdir -p "$W/tg"; tg
chk "env carries the credential and the pinned label" '[ "$(tgval INFLUX_USER)" = dev_X ] && [ "$(tgval INFLUX_PASSWORD)" = p-1 ] && [ "$(tgval DEVICE_LABEL)" = KIB-SON-12345678 ]'
chk "env file mode 600" '[ "$(mode "$W/tg/env")" = 600 ]'
echo "== telegraf: must-flag"
reset; good_influx "$GOOD"; rm -rf "$W/tg"; mkdir -p "$W/tg"; : > "$W/tg/env"; chmod 644 "$W/tg/env"; tg
chk "pre-existing 0644 env file ends at 600" '[ "$(mode "$W/tg/env")" = 600 ] && [ "$(tgval INFLUX_USER)" = dev_X ]'
reset; good_influx "$SPOOF"; printf '{"device_id": "KIB-SON-99999999"}\n' > "$SPOOF/ga-identity.json"; rm -rf "$W/tg"; mkdir -p "$W/tg"; tg
chk "spoofed prefix dir only: no credential, label unknown" '[ -z "$(tgval INFLUX_USER)" ] && [ -z "$(tgval INFLUX_PASSWORD)" ] && [ "$(tgval DEVICE_LABEL)" = unknown ]'
reset; printf 'username: dev_X\npassword: p\rINFLUX_USER=evil\n' > "$GOOD/ga-fleet-influx.yaml"; rm -rf "$W/tg"; mkdir -p "$W/tg"; tg
chk "CR in password: credential absent, no forged line" '! grep -q evil "$W/tg/env" && [ -z "$(tgval INFLUX_PASSWORD)" ] && [ "$RC" = 0 ]'
chk "refusal is loud: stderr WARNING + journal warning" 'grep -q WARNING "$W/err" && grep -q daemon.warning "$W/logger.log"'

echo "== ga-telemetry-env: /share enroll state"
printf 'GA_FLEET_ENV=prod\n' > "$W/conf-default"
printf '{"fleet_env": "staging"}\n' > "$W/state-real.json"
te() { env GA_SERVICES_CONF_LIB="$SVCLIB" GA_TENV_CONF_DEFAULT="$W/conf-default" GA_TENV_CONF_OVERRIDE="$W/none" GA_TENV_NO_LOGGER=1 \
  GA_TENV_ENROLL_STATE="$1" timeout 6 sh "$TENV" > "$W/out" 2> "$W/err"; RC=$?; }
te "$W/state-real.json"; chk "regular file is read (drift warning shown)" '[ "$RC" = 0 ] && grep -q "ga-enroll last declared" "$W/err"'
ln -sf "$W/state-real.json" "$W/state-link.json"; te "$W/state-link.json"
chk "symlink is not followed" '[ "$RC" = 0 ] && ! grep -q "ga-enroll last declared" "$W/err"'
rm -f "$W/state-fifo"; mkfifo "$W/state-fifo"; te "$W/state-fifo"
chk "FIFO does not hang and is not read" '[ "$RC" = 0 ] && ! grep -q "ga-enroll last declared" "$W/err"'

echo "== ga-uplink-ladder: wifi_in_range"
fn=$(sed -n '/^wifi_in_range() {/,/^}/p' "$LADDER")
chk "wifi_in_range found in the live script" '[ -n "$fn" ]'
cat > "$W/nmcli" <<'STUB'
#!/bin/sh
case "$*" in
  *"connection show"*) echo "802-11-wireless.ssid:$STUB_SSID" ;;
  *"device wifi list"*) cat "$STUB_LIST" ;;
esac
STUB
chmod +x "$W/nmcli"
inrange() { # inrange <profile-ssid> <wifi-list-content>
  printf '%s\n' "$2" > "$W/list"
  ( NMCLI="$W/nmcli" STUB_SSID="$1" STUB_LIST="$W/list"; export STUB_SSID STUB_LIST; eval "$fn"; wifi_in_range prof ) 2>/dev/null
}
chk "exact SSID in range: counted" 'inrange "Home" "Other
Home"'
chk "regex-looking SSID matched literally: counted" 'inrange "Ho.e" "Ho.e"'
chk "SSID that is only a regex match of another is NOT in range" '! inrange "Ho.e" "Home"'

echo "== ga-wifi-watchdog: beacon-loss query"
chk "journalctl is restricted to wpa_supplicant" 'grep -E "^[^#]*journalctl[^|]*(_COMM=wpa_supplicant|-u wpa_supplicant)" "$WDOG" | grep -q BEACON_LOSS_WINDOW_MIN'

[ "$ran" -ge 37 ] || { echo "FAIL: only $ran checks ran"; exit 1; }
echo "$ran checks, $bad failed"; exit $((bad > 0))
