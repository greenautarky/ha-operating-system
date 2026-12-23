#!/bin/bash
# share_read/selftest.sh - root scripts read add-on-writable files only through ga-share-read.
#   (a) the REAL helper (dash, and busybox ash when present):
#       must-flag : FIFO (returns in <= 3 s, no bytes), symlink, dangling symlink, oversize, directory
#                   -> distinct exit codes, refusal logged at warning; a stalled read -> timeout code
#       must-pass : a regular file comes back byte for byte (also exactly at the cap, and empty);
#                   the sourced function gives the same answers
#   (b) the REAL migrated scripts driven on fixtures:
#       ga-telemetry-gate (consent store), ga-enroll (core.uuid), ga-telegraf-env / ga-fluent-bit-env
#       (core.uuid), ga-stage-vendored-components (compat manifest)
#       must-flag : symlinked / FIFO / oversize input is not used and nothing blocks
#       must-pass : the same input as a regular file is used as before
#   (c) lint.py on the LIVE overlay trees: no direct read of /mnt/data/supervisor/{share,homeassistant}
#       outside the helper; fixtures it MUST flag and MUST NOT flag; 0 files inspected = FAIL
# GA_SHARE_READ_REPO points it at another tree (red proof). A helper that cannot be found, or too few checks = FAIL.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"; ROOT="${GA_SHARE_READ_REPO:-$(cd "$HERE/../../.." && pwd)}"
OV="$ROOT/buildroot-external/rootfs-overlay/usr"
H="$OV/libexec/ga-share-read"
GATE="$OV/sbin/ga-telemetry-gate"; ENROLL="$OV/libexec/ga-enroll"; STAGE="$OV/libexec/ga-stage-vendored-components"
TGENV="$ROOT/buildroot-external/package/telegraf/ga-telegraf-env"; FBENV="$ROOT/buildroot-external/package/fluent-bit-config/ga-fluent-bit-env"
PUB="$OV/libexec/ga-share-publish"; GMF="$OV/libexec/ga-gm-host-fleet"; BAKED_CONF="$ROOT/buildroot-external/rootfs-overlay/etc/ga-services.conf"
W="$(mktemp -d "${TMPDIR:-/tmp}/shareread-XXXXXX")"; trap 'rm -rf "$W"' EXIT
ran=0; bad=0
ok() { ran=$((ran+1)); echo "  ok    $1"; }
no() { ran=$((ran+1)); bad=$((bad+1)); echo "  FAIL  $1"; }
chk() { if eval "$2"; then ok "$1"; else no "$1"; fi; }
now() { date +%s; }

echo "== (a) the helper"
if [ -f "$H" ] && [ -x "$H" ]; then ok "ga-share-read exists and is executable"; else no "ga-share-read missing or not executable: $H"; fi
chk "helper is POSIX sh (shebang /bin/sh, no bash-isms by shellcheck -s sh)" \
  'head -1 "$H" 2>/dev/null | grep -qx "#!/bin/sh" && { ! command -v shellcheck >/dev/null || shellcheck -s sh -S error "$H" >/dev/null 2>&1; }'
mkdir -p "$W/bin" "$W/d"
printf '#!/bin/sh\necho "$*" >> "%s/logger.log"\n' "$W" > "$W/bin/logger"; chmod +x "$W/bin/logger"
printf '#!/bin/sh\nsleep 30\n' > "$W/slowhead"; chmod +x "$W/slowhead"
SECRET="$W/root-only.txt"; echo "secret-root-only" > "$SECRET"
SHELLS="dash"; command -v busybox >/dev/null 2>&1 && SHELLS="$SHELLS busybox"
command -v dash >/dev/null 2>&1 || SHELLS="${SHELLS#dash }"
for sh in $SHELLS; do
  case "$sh" in busybox) run=(busybox ash) ;; *) run=("$sh") ;; esac
  D="$W/d/$sh"; mkdir -p "$D"
  printf 'line one\nline "two" {json}\n' > "$D/reg"; : > "$D/empty"; mkfifo "$D/fifo"; mkdir "$D/dir"
  ln -s "$SECRET" "$D/link"; ln -s "$D/nonexistent" "$D/dangling"; ln -s "$D/reg" "$D/link-to-reg"
  head -c 5000 /dev/zero | tr '\0' x > "$D/big"; head -c 64 /dev/zero | tr '\0' y > "$D/exact"
  sr() { : > "$W/logger.log"; t0=$(now); PATH="$W/bin:$PATH" timeout 8 "${run[@]}" "$H" "$@" > "$W/out" 2> "$W/err"; RC=$?; EL=$(( $(now) - t0 )); }
  echo "-- $sh: must-pass"
  sr "$D/reg"; chk "$sh: regular file: exit 0, content byte for byte" '[ "$RC" = 0 ] && cmp -s "$W/out" "$D/reg"'
  sr "$D/empty"; chk "$sh: empty regular file: exit 0, no bytes" '[ "$RC" = 0 ] && [ ! -s "$W/out" ]'
  sr "$D/exact" 64; chk "$sh: file exactly at the cap is read" '[ "$RC" = 0 ] && cmp -s "$W/out" "$D/exact"'
  sr "$D/reg"; chk "$sh: a read that works logs nothing" '[ ! -s "$W/logger.log" ] && [ ! -s "$W/err" ]'
  chk "$sh: sourced function gives the same answer" \
    '[ "$(GA_SHARE_READ_LIB=1 "${run[@]}" -c ". \"$H\"; ga_share_read \"$D/reg\"" 2>/dev/null)" = "$(cat "$D/reg")" ]'
  echo "-- $sh: must-flag"
  sr "$D/fifo"; chk "$sh: FIFO: refused (11) within 3 s, no bytes (took ${EL}s, exit $RC)" '[ "$RC" = 11 ] && [ "$EL" -le 3 ] && [ ! -s "$W/out" ]'
  # a standalone-shell busybox runs its own logger/head and ignores the PATH stubs: the journal line is then checked on dash only
  chk "$sh: FIFO refusal is reported (stderr; journal at warning where logger is stubbed)" 'grep -q "ga-share-read" "$W/err" && { [ "$sh" = busybox ] || grep -q "daemon.warning" "$W/logger.log"; }'
  sr "$D/link"; chk "$sh: symlink to a root-only file: refused (11), content not returned" '[ "$RC" = 11 ] && ! grep -q secret-root-only "$W/out"'
  sr "$D/link-to-reg"; chk "$sh: symlink to a regular file: refused (11)" '[ "$RC" = 11 ] && [ ! -s "$W/out" ]'
  sr "$D/dangling"; chk "$sh: dangling symlink: refused (11), not 'missing'" '[ "$RC" = 11 ]'
  sr "$D/dir"; chk "$sh: directory: refused (11)" '[ "$RC" = 11 ] && [ ! -s "$W/out" ]'
  sr "$D/big" 4096; chk "$sh: oversize: refused (12), no bytes, reported" '[ "$RC" = 12 ] && [ ! -s "$W/out" ] && grep -q "exceed" "$W/err"'
  sr "$D/reg" 5; chk "$sh: cap below the size refuses (12)" '[ "$RC" = 12 ]'
  sr "$D/none"; chk "$sh: missing: 10 and silent" '[ "$RC" = 10 ] && [ ! -s "$W/err" ] && [ ! -s "$W/logger.log" ]'
  sr; chk "$sh: no argument: 2" '[ "$RC" = 2 ]'
  # a read that stalls after the type check: the child is killed at the bound (head stubbed on PATH for this one call only)
  if [ "$sh" = busybox ]; then echo "  skip  busybox: stalled-read check needs a PATH stub, which this busybox ash ignores (dash covers it)"; else
  mkdir -p "$W/slow"; ln -sf "$W/slowhead" "$W/slow/head"
  : > "$W/logger.log"; t0=$(now); PATH="$W/slow:$W/bin:$PATH" GA_SHARE_READ_TIMEOUT=1 timeout 8 "${run[@]}" "$H" "$D/reg" > "$W/out" 2> "$W/err"; RC=$?; EL=$(( $(now) - t0 ))
  chk "$sh: stalled read: timeout code 13 within 4 s (took ${EL}s, exit $RC)" '[ "$RC" = 13 ] && [ "$EL" -le 4 ]'; fi
done

echo "== (b) the real scripts"
export GA_SHARE_READ="$H"
export GA_SERVICES_CONF_LIB="$OV/libexec/ga-services-conf.sh"   # the loader ga-enroll and the env builders source
mkdir -p "$W/s"
UUID_GOOD="0123abcd-4567-89ab-cdef-0123456789ab"
printf '{"data":{"uuid":"%s"}}\n' "$UUID_GOOD" > "$W/s/uuid-reg"
ln -s "$W/s/uuid-reg" "$W/s/uuid-link"; mkfifo "$W/s/uuid-fifo"
{ printf '{"data":{"uuid":"%s"},"pad":"' "$UUID_GOOD"; head -c 1100000 /dev/zero | tr '\0' x; printf '"}\n'; } > "$W/s/uuid-big"

echo "-- ga-telemetry-gate"
printf '1\n' > "$W/s/policy"
printf '{"version":1,"key":"greenautarky_telemetry","data":{"error_logs":true,"metrics":false}}\n' > "$W/s/consent-reg"
ln -s "$W/s/consent-reg" "$W/s/consent-link"; mkfifo "$W/s/consent-fifo"
{ printf '{"data":{"error_logs":true,"pad":"'; head -c 1100000 /dev/zero | tr '\0' x; printf '"}}\n'; } > "$W/s/consent-big"
gate() { t0=$(now); STORE_PATH="$1" POLICY_VERSION_FILE="$W/s/policy" MARKER_DIR="$W/s/m" timeout 10 sh "$GATE" tier1 > "$W/out" 2> "$W/err"; RC=$?; EL=$(( $(now) - t0 )); }
gate "$W/s/consent-reg"; chk "gate: regular consent store: consent given (exit 0)" '[ "$RC" = 0 ]'
gate "$W/s/consent-link"; chk "gate: symlinked consent store: not used, consent withheld (exit $RC)" '[ "$RC" = 1 ]'
gate "$W/s/consent-fifo"; chk "gate: FIFO consent store: withheld within 3 s (took ${EL}s, exit $RC)" '[ "$RC" = 1 ] && [ "$EL" -le 3 ]'
gate "$W/s/consent-big"; chk "gate: oversize consent store: not used, consent withheld (exit $RC)" '[ "$RC" = 1 ]'

echo "-- ga-enroll"
printf '#!/bin/sh\necho "198.51.100.9 fleet.greenautarky.com"\n' > "$W/bin/getent"
printf '#!/bin/sh\nprev=""; for a in "$@"; do [ "$prev" = "-d" ] && printf "%%s\\n" "$a" >> "$CURL_LOG"; prev="$a"; done\nprintf %s '"'"'{"status":"pending","provisional_id":"kibu-test","enroll_count":1,"registries":{"ghcr.io":{"username":"u","password":"p"}}}'"'"'\n' > "$W/bin/curl"
printf '#!/bin/sh\necho "5: wt0    inet 198.51.100.7/32 scope global wt0"\n' > "$W/bin/ip"
chmod +x "$W/bin/getent" "$W/bin/curl" "$W/bin/ip"
enroll() { rm -rf "$W/e"; mkdir -p "$W/e/share" "$W/e/stage"; : > "$W/e/curl.log"; t0=$(now)
  CURL_LOG="$W/e/curl.log" PATH="$W/bin:$PATH" GA_ENROLL_CONF_DEFAULT="$BAKED_CONF" GA_ENROLL_CONF_OVERRIDE="$W/e/none" \
  GA_ENROLL_CREDS_FILE="$W/e/creds.json" GA_ENROLL_STATE_FILE="$W/e/share/state.json" GA_ENROLL_NB_ENV="$W/e/none" \
  GA_ENROLL_HA_UUID_STORE="$1" GA_SHARE_PUBLISH="$PUB" GA_SHARE_STAGE_DIR="$W/e/stage" GA_ENROLL_ENDPOINT_FILE="$W/e/endpoint.json" \
  GA_GM_HOST_FLEET="$GMF" GA_GM_DATA_DIR="$W/e/gm" GA_BOARD_CONF="$W/e/none" GA_ENROLL_REFUSED_FILE="$W/e/share/refused.json" \
  GA_ENROLL_SSH_POSTURE="$W/e/none" GA_ENROLL_SSH_HOST_PUB="$W/e/none" timeout 20 sh "$ENROLL" > "$W/out" 2> "$W/err"; RC=$?; EL=$(( $(now) - t0 )); }
sentuuid() { jq -r '.ha_uuid // empty' "$W/e/curl.log" 2>/dev/null | head -1; }
enroll "$W/s/uuid-reg"; chk "enroll: regular core.uuid: sent as ha_uuid (exit $RC)" '[ "$RC" = 0 ] && [ "$(sentuuid)" = "$UUID_GOOD" ]'
enroll "$W/s/uuid-link"; chk "enroll: symlinked core.uuid: not read, ha_uuid empty (exit $RC)" '[ "$RC" = 0 ] && [ -z "$(sentuuid)" ]'
enroll "$W/s/uuid-fifo"; chk "enroll: FIFO core.uuid: finishes within 10 s, ha_uuid empty (took ${EL}s, exit $RC)" '[ "$RC" = 0 ] && [ "$EL" -le 10 ] && [ -z "$(sentuuid)" ]'
enroll "$W/s/uuid-big"; chk "enroll: oversize core.uuid: not read, ha_uuid empty (exit $RC)" '[ "$RC" = 0 ] && [ -z "$(sentuuid)" ]'

echo "-- ga-telegraf-env / ga-fluent-bit-env"
printf 'GA_DATA_ROOT_UNRESOLVED=/nonexistent/x\nga_data_root() { echo "%s/root"; }\n' "$W" > "$W/dataroot.sh"; mkdir -p "$W/root"
printf '%s\n' "$UUID_GOOD" > "$W/s/raw-uuid"; ln -s "$W/s/raw-uuid" "$W/s/raw-link"
tg() { rm -rf "$W/tg"; mkdir -p "$W/tg"; t0=$(now); env PATH="$W/bin:$PATH" GA_TELEGRAF_DIR="$W/tg" GA_DATA_ROOT_LIB="$W/dataroot.sh" GA_TELEMETRY_ENV_BIN=/bin/false \
  GA_HA_UUID_FILE="$1" timeout 20 sh "$TGENV" > "$W/out" 2> "$W/err"; RC=$?; EL=$(( $(now) - t0 )); sed -n 's/^DEVICE_UUID=//p' "$W/tg/env" 2>/dev/null; }
fb() { rm -rf "$W/fb"; t0=$(now); env PATH="$W/bin:$PATH" GA_FLUENT_BIT_DIR="$W/fb" GA_DATA_ROOT_LIB="$W/dataroot.sh" GA_TELEMETRY_ENV_BIN=/bin/false \
  GA_TELEMETRY_ENV_BRIDGE="$W/none/x.json" GA_HA_UUID_FILE="$1" timeout 20 sh "$FBENV" > "$W/out" 2> "$W/err"; RC=$?; EL=$(( $(now) - t0 )); sed -n 's/^DEVICE_UUID=//p' "$W/fb/env" 2>/dev/null; }
printf '#!/bin/sh\nexit 0\n' > "$W/bin/sleep"; chmod +x "$W/bin/sleep"
for b in tg fb; do
  v=$($b "$W/s/raw-uuid"); chk "$b: regular core.uuid: DEVICE_UUID is the uuid (got '$v')" '[ "$v" = "$UUID_GOOD" ]'
  v=$($b "$W/s/raw-link"); chk "$b: symlinked core.uuid: DEVICE_UUID unknown (got '$v')" '[ "$v" = unknown ]'
  $b "$W/s/uuid-fifo" > "$W/v"; chk "$b: FIFO core.uuid: finishes within 10 s, DEVICE_UUID unknown (took ${EL}s)" '[ "$(cat "$W/v")" = unknown ] && [ "$EL" -le 10 ]'
done

echo "-- ga-stage-vendored-components (compat manifest)"
mkdir -p "$W/st/src/comp" "$W/st/priv"
printf '{"domain":"comp","version":"1.0.0"}\n' > "$W/st/src/comp/manifest.json"; echo code > "$W/st/src/comp/__init__.py"
stage() { t0=$(now); GA_STAGE_SRC="$W/st/src" GA_STAGE_SHARE_DST="$W/st/share" GA_STAGE_PRIV_GLOB="$W/st/priv/*_ga_manager" timeout 20 sh "$STAGE" > "$W/out" 2> "$W/err"; RC=$?; EL=$(( $(now) - t0 )); }
rm -rf "$W/st/share"; stage
inode1=$(stat -c %i "$W/st/share/comp/manifest.json" 2>/dev/null)
stage; inode2=$(stat -c %i "$W/st/share/comp/manifest.json" 2>/dev/null)
chk "stage: an unchanged regular manifest is recognised as current (not rewritten)" '[ -n "$inode1" ] && [ "$inode1" = "$inode2" ]'
rm -rf "$W/st/share/comp/manifest.json"; ln -s "$W/st/src/comp/manifest.json" "$W/st/share/comp/manifest.json"; stage
chk "stage: a manifest that is a symlink is not trusted: restaged as a regular file" '[ -f "$W/st/share/comp/manifest.json" ] && [ ! -L "$W/st/share/comp/manifest.json" ]'
rm -rf "$W/st/share/comp/manifest.json"; mkfifo "$W/st/share/comp/manifest.json"; stage
chk "stage: a manifest that is a FIFO does not block and is restaged (took ${EL}s)" '[ "$EL" -le 10 ] && [ -f "$W/st/share/comp/manifest.json" ] && [ ! -p "$W/st/share/comp/manifest.json" ]'

echo "== (c) lint: no direct read of the add-on-writable paths outside the helper"
LINT="$HERE/lint.py"
out=$(python3 -I "$LINT" --root "$ROOT" 2>&1); lrc=$?
echo "$out" | sed 's/^/    /' | head -30
nfiles=$(printf '%s\n' "$out" | sed -n 's/^inspected \([0-9]*\) files.*/\1/p')
chk "lint inspected files on the live trees ($nfiles)" '[ "${nfiles:-0}" -gt 50 ]'
chk "live overlay trees: no direct read (exit $lrc)" '[ "$lrc" = 0 ]'
for f in "$HERE"/fixtures/must-flag/*.sh; do
  python3 -I "$LINT" --file "$f" > "$W/l.out" 2>&1; frc=$?; chk "lint flags $(basename "$f")" '[ "$frc" = 1 ] && grep -q "^violation:" "$W/l.out"'
done
for f in "$HERE"/fixtures/must-pass/*.sh; do
  python3 -I "$LINT" --file "$f" > "$W/l.out" 2>&1; frc=$?; chk "lint passes $(basename "$f")" '[ "$frc" = 0 ] && grep -q "inspected 1 files, 0 violations" "$W/l.out"'
done
mkdir -p "$W/emptyroot"; python3 -I "$LINT" --root "$W/emptyroot" > "$W/l.out" 2>&1; frc=$?
chk "lint fails when it inspects 0 files" '[ "$frc" = 1 ] && grep -q "inspected 0 files" "$W/l.out"'
nflag=$(ls "$HERE"/fixtures/must-flag/*.sh 2>/dev/null | wc -l); npass=$(ls "$HERE"/fixtures/must-pass/*.sh 2>/dev/null | wc -l)
chk "fixtures present (flag $nflag, pass $npass)" '[ "$nflag" -ge 5 ] && [ "$npass" -ge 2 ]'

echo "$ran checks, $bad failed"
[ "$ran" -ge 60 ] || { echo "FAIL: only $ran checks ran"; exit 1; }
[ "$bad" = 0 ]
