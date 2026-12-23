#!/bin/sh
# ota_resume — ga-rauc-install fetches resumably and installs only a verified
# bundle (Odoo #2136).
#
# The REAL ga-rauc-install runs with the REAL curl against a REAL HTTPS server
# (range_server.py: Range, ETag/If-Range, fault injection) on a mesh address,
# inside an unprivileged user+network+PID namespace:
#   - the namespace has only `lo`; the mesh address is added there, so the
#     installer's `curl --resolve ota.greenautarky.com:443:<mesh ip>` reaches
#     the fixture and nothing else;
#   - TLS is verified against a throw-away CA (CURL_CA_BUNDLE), never -k;
#   - only rauc, systemctl and sync are stubbed. curl is NOT stubbed: its
#     resume behaviour is the thing under test (rule 8);
#   - --kill-child: when a case ends, every process in its PID namespace dies,
#     including the installer's detached `sleep 5 && systemctl reboot` - it can
#     never outlive the case and reach a real systemctl (the 2026-08-28 reboot
#     incident of the old fixtures).
#
#   OTAR-01  clean fetch: verified, installed, state cleared, wire bytes = size
#   OTAR-02  three cuts mid-download: resumed with Range + If-Range, wire bytes
#            ~1.0x the bundle (not 3x), the installed file is the served one
#   OTAR-03  a stall (server silent): detected by the stall limit, resumed
#   OTAR-04  per-rc slot 404 -> the prod slot (sidecar decides the slot)
#   OTAR-05  per-rc slot NETWORK error -> NO prod fallback, retried, gives up
#   OTAR-05c per-rc slot HTTP 503 / 403 -> NO prod fallback either (404 only)
#   OTAR-06  sha256 mismatch: never installed, partial discarded, status failed
#   OTAR-07  the build changes between attempts: the partial is dropped
#   OTAR-08  a killed run leaves the accepted request; a run without a new
#            request resumes it from the partial (boot re-arm path)
#   OTAR-09  a new request in ga_manager's directory supersedes a retrying run
#   OTAR-10  a complete partial (crash before rename): 416 -> verified, installed
#   OTAR-11  not staged anywhere: permanent, one attempt, status failed
#   OTAR-12  the status file is valid JSON with exactly the fixture's keys and
#            types, and shows a downloading phase with bytes and total
#   OTAR-13  the units: no fixed start timeout, boot re-arm unit enabled
#   OTAR-14  the same bytes re-published (new ETag): If-Range refused -> restart
#   OTAR-15  a store without Range support: the partial is dropped, fetched whole
#   OTAR-16  the per-run deadline counts uptime, ends retries before the limit
#   OTAR-17  the attempt count is persisted: a resumed run continues it
#   OTAR-18  a long backoff pause keeps the status fresh (heartbeat)
#   OTAR-19  a long rauc install keeps the status fresh; the writer stops after
#   OTAR-D01..D10  the delta payload (ADR-0056) and its fallbacks
#   OTAR-D11 the delta probe gets one try, then the full bundle (no backoff)
#   OTAR-D12 a killed delta download resumes; a failed probe keeps its partial
#   OTAR-D13 full and delta attempts are counted apart and survive a reboot
#   OTAR-D14 a delta is only taken from the slot of the requested release
#   OTAR-D15 a corrected delta under the same name is tried again
#
# GA_OTAR_INSTALLER replaces the installer under test (red proof against an
# older version). GA_T_SHELL runs it with another shell ("busybox sh" = the
# device's shell).
set -u

ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
HERE="$ROOT/tests/ga_tests/ota_resume"
EXT="$ROOT/buildroot-external/rootfs-overlay"
INSTALLER="${GA_OTAR_INSTALLER:-$EXT/usr/sbin/ga-rauc-install}"
UNITS="$EXT/usr/lib/systemd/system"
# Pinned here, not read from the tree under test (rule 7).
OTA_HOST=ota.greenautarky.com
MESH_IP=$(printf '100.%d.0.21' 100)
V1=18.4.1.6
V2=18.4.1.7
RC=BOSv1.6.2-rc1
SIZE=$((4 * 1024 * 1024))
MIB=$((1024 * 1024))

pass=0; fail=0
PASS() { echo "  PASS  $1"; pass=$((pass+1)); }
FAIL() { echo "  FAIL  $1${2:+ ($2)}"; fail=$((fail+1)); }
ok() { if eval "$2"; then PASS "$1"; else FAIL "$1" "${3:-}"; fi; }

for t in python3 openssl curl sha256sum ip; do
  command -v "$t" >/dev/null 2>&1 || { echo "FATAL: $t missing - this suite must not pass without running" >&2; exit 1; }
done

# ── the namespace runner (fail closed if none can be made) ──────────────────
NS=""
if unshare -rn --pid --fork --kill-child --mount-proc sh -c 'ip link set lo up && ip addr add 192.0.2.99/32 dev lo' 2>/dev/null; then
  NS="unshare -rn --pid --fork --kill-child --mount-proc"
elif sudo -n unshare -n --pid --fork --kill-child --mount-proc sh -c 'ip link set lo up && ip addr add 192.0.2.99/32 dev lo' 2>/dev/null; then
  NS="sudo -n unshare -n --pid --fork --kill-child --mount-proc"
fi
if [ -z "$NS" ]; then
  echo "FATAL: cannot create a network+PID namespace here - this suite must not pass without running" >&2
  exit 1
fi

WORK="$(mktemp -d -t ota-resume-XXXXXX)"
# OTAR_KEEP=1 keeps the work directory for debugging (printed at the end).
if [ -n "${OTAR_KEEP:-}" ]; then trap 'echo "kept: $WORK"' EXIT
else trap 'rm -rf "$WORK" 2>/dev/null || sudo -n rm -rf "$WORK" 2>/dev/null' EXIT; fi

# ── a throw-away CA and the store's certificate ─────────────────────────────
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=ota-resume-test-ca \
  -keyout "$WORK/ca.key" -out "$WORK/ca.pem" >/dev/null 2>&1
openssl req -newkey rsa:2048 -nodes -subj "/CN=$OTA_HOST" \
  -keyout "$WORK/srv.key" -out "$WORK/srv.csr" >/dev/null 2>&1
printf 'subjectAltName=DNS:%s\n' "$OTA_HOST" > "$WORK/san.ext"
openssl x509 -req -in "$WORK/srv.csr" -CA "$WORK/ca.pem" -CAkey "$WORK/ca.key" -CAcreateserial \
  -days 2 -extfile "$WORK/san.ext" -out "$WORK/srv.pem" >/dev/null 2>&1
[ -s "$WORK/srv.pem" ] || { echo "FATAL: could not make the test certificate" >&2; exit 1; }

# ── stubs: rauc records the sha256 of what it is asked to install ──────────
STUBS="$WORK/stubs"; mkdir -p "$STUBS"
cat > "$STUBS/rauc" <<'EOF'
#!/bin/sh
case "$1" in
  info) case "$2" in *.delta.raucb) [ ! -e "$OTAR_CASE/delta_info_fail" ] || exit 1 ;; esac; exit 0 ;;
  install) echo "rauc install $2 $(sha256sum "$2" | cut -d' ' -f1)" >> "$OTAR_CASE/calls"; sleep "${OTAR_RAUC_SLEEP:-0}"
           # a delta bundle the hook refuses: its reason code, as rauc-hook-delta writes it
           # the RAUC hook could not verify the bootloader (exit 14): it keeps its marker, install fails
           if [ -e "$OTAR_CASE/set_marker" ]; then printf 'boot_id=boot-A\nsince=%s\n' "$(date +%s)" > "$OTAR_CASE/bl-marker"; exit 1; fi
           case "$2" in *.delta.raucb) if [ -e "$OTAR_CASE/delta_hook_reason" ]; then
               mkdir -p "$(dirname "$GA_DELTA_REASON_FILE")"; cp "$OTAR_CASE/delta_hook_reason" "$GA_DELTA_REASON_FILE"; exit 1; fi ;; esac
           [ ! -e "$OTAR_CASE/full_install_fails" ] || case "$2" in *.delta.raucb) ;; *) exit 1 ;; esac
           exit 0 ;;
esac
exit 1
EOF
for c in systemctl sync; do
  printf '#!/bin/sh\necho "%s $*" >> "$OTAR_CASE/calls"\nexit 0\n' "$c" > "$STUBS/$c"
done
printf '#!/bin/sh\nexit 0\n' > "$STUBS/resolver"
chmod +x "$STUBS"/*

# ── the store: bundles + sidecars ───────────────────────────────────────────
mkbundle() {  # <relpath> — random content + a sidecar naming it
  mkdir -p "$(dirname "$WORK/store/$1")"
  head -c "$SIZE" /dev/urandom > "$WORK/store/$1"
  printf '%s  %s\n' "$(sha256sum "$WORK/store/$1" | cut -d' ' -f1)" "$(basename "$1")" > "$WORK/store/$1.sha256"
}
RC_PATH="releases/$V1/$RC/haos_ihost-$V1.raucb"
PROD_PATH="releases/$V1/haos_ihost-$V1.raucb"
V2_PATH="releases/$V2/haos_ihost-$V2.raucb"
STORE0="$WORK/store0"
mkbundle "$RC_PATH"; mkbundle "$PROD_PATH"; mkbundle "$V2_PATH"
cp -a "$WORK/store" "$STORE0"
sha() { sha256sum "$1" | cut -d' ' -f1; }
RC_SHA=$(sha "$WORK/store/$RC_PATH")
PROD_SHA=$(sha "$WORK/store/$PROD_PATH")
V2_SHA=$(sha "$WORK/store/$V2_PATH")

# ── one case = one namespace: server + installer ────────────────────────────
fresh() {  # <case> [control-json]
  C="$WORK/case/$1"; rm -rf "$C"; mkdir -p "$C/gm" "$C/stage" "$C/state" "$C/run"
  : > "$C/calls"; : > "$C/log"; : > "$C/statuslog"
  printf '%s\n' "${2:-{\}}" > "$C/control.json"
  printf '%s\n' "$MESH_IP" > "$C/pin"
  printf 'NAME="GA OS"\nVARIANT_ID=ihost\n' > "$C/os-release"
  rm -rf "$WORK/store"; cp -a "$STORE0" "$WORK/store"
}
INSTENV=""
KILL_AFTER=""
run() {  # [installer args...] — runs in the case's namespace
  # shellcheck disable=SC2086  # $NS and $INSTENV must word-split
  $NS env OTAR_CASE="$C" OTAR_SRV="$HERE/range_server.py" OTAR_WORK="$WORK" \
      OTAR_IP="$MESH_IP" OTAR_KILL="$KILL_AFTER" OTAR_INSTALLER="$INSTALLER" OTAR_SH="${GA_T_SHELL:-sh}" \
      sh -c '
    ip link set lo up && ip addr add "$OTAR_IP/32" dev lo || exit 90
    python3 -I "$OTAR_SRV" --addr "$OTAR_IP" --port 443 --root "$OTAR_WORK/store" \
      --cert "$OTAR_WORK/srv.pem" --key "$OTAR_WORK/srv.key" --control "$OTAR_CASE/control.json" \
      --log "$OTAR_CASE/log" --ready "$OTAR_CASE/ready" 2> "$OTAR_CASE/server.err" &
    i=0; while [ ! -e "$OTAR_CASE/ready" ] && [ $i -lt 100 ]; do sleep 0.1; i=$((i+1)); done
    [ -e "$OTAR_CASE/ready" ] || exit 91
    rm -f "$OTAR_CASE/ready"
    # status snapshots for OTAR-12 (every 0.2 s while the installer runs)
    ( while :; do [ -f "$OTAR_CASE/gm/ga-rauc-install.status" ] && cat "$OTAR_CASE/gm/ga-rauc-install.status" >> "$OTAR_CASE/statuslog"; sleep 0.2; done ) &
    if [ -n "$OTAR_KILL" ]; then T="timeout -s KILL $OTAR_KILL"; else T="timeout -s KILL 120"; fi
    $T env PATH="$OTAR_WORK/stubs:$PATH" CURL_CA_BUNDLE="$OTAR_WORK/ca.pem" \
      GA_GM_DATA_DIR="$OTAR_CASE/gm" GA_STAGING_DIR="$OTAR_CASE/stage" \
      GA_OTA_STATE_DIR="$OTAR_CASE/state" GA_OTA_PHASE_FILE="$OTAR_CASE/phase" \
      GA_OTA_ACTIVE_FILE="$OTAR_CASE/pin" GA_RESOLVE_OTA_BIN="$OTAR_WORK/stubs/resolver" \
      GA_OS_RELEASE="$OTAR_CASE/os-release" GA_OTA_IDENT_DIR="$OTAR_CASE/run" \
      GA_JOURNAL_DUMP_BIN=/nonexistent \
      GA_OTA_BACKOFF_S=1 GA_OTA_BACKOFF_MAX_S=1 GA_OTA_STALL_S=2 GA_OTA_LOW_SPEED=1024 \
      GA_RELEASE_FILE="$OTAR_CASE/ga-release" GA_DELTA_REASON_FILE="$OTAR_CASE/run/delta-reason" \
      GA_OTA_STATUS_EVERY_S=1 GA_OTA_MAX_ATTEMPTS=6 '"$INSTENV"' \
      $OTAR_SH "$OTAR_INSTALLER" "$@" > "$OTAR_CASE/out" 2>&1
    echo $? > "$OTAR_CASE/rc"
  ' sh "$@"
}
rc() { cat "$C/rc" 2>/dev/null; }
out() { tr '\n' ';' < "$C/out" | tail -c 900; }
installed() { awk '$1 == "rauc" && $2 == "install" { print $4 }' "$C/calls"; }
n_installs() { grep -c '^rauc install ' "$C/calls"; }
# body bytes the server wrote for paths containing <substr>
wire() { python3 -I -c 'import json,sys
t=0
for l in open(sys.argv[1]):
    r=json.loads(l)
    if r["path"].endswith(sys.argv[2]): t+=r["sent"]
print(t)' "$C/log" "$1"; }
reqs() { python3 -I -c 'import json,sys
for l in open(sys.argv[1]):
    r=json.loads(l)
    if r["path"].endswith(sys.argv[2]): print(r["status"], r.get("range") or "-", r.get("if_range") or "-", r["sent"], r["cut"])' "$C/log" "$1"; }
state_present() { [ -f "$C/state/request" ]; }

echo "--- clean fetch ---"
fresh r01
run "$V1" "$RC"
ok "OTAR-01 clean fetch: rc 0, the served per-rc bundle is installed once" \
   "[ \"\$(rc)\" = 0 ] && [ \"\$(installed)\" = '$RC_SHA' ] && [ \"\$(n_installs)\" = 1 ]" "rc=$(rc) installed=$(installed) out: $(out)"
ok "OTAR-01b ... the accepted request is cleared, the reboot is scheduled" \
   "! state_present && grep -q 'scheduling reboot' '$C/out'"
ok "OTAR-01c ... wire bytes for the bundle = its size ($SIZE)" "[ \"\$(wire $RC_PATH)\" = $SIZE ]" "wire=$(wire $RC_PATH)"

echo "--- resume ---"
fresh r02 "{\"cut_after\": $MIB, \"cut_count\": 3}"
run "$V1" "$RC"
ok "OTAR-02 three cuts: rc 0 and the served bundle is installed" \
   "[ \"\$(rc)\" = 0 ] && [ \"\$(installed)\" = '$RC_SHA' ]" "rc=$(rc) out: $(out)"
ok "OTAR-02b ... attempts 2-4 asked for the rest with Range + If-Range and got 206" \
   "[ \"\$(reqs $RC_PATH | grep -c '^206 bytes=[0-9]*- \"')\" = 3 ]" "reqs: $(reqs $RC_PATH | tr '\n' ';')"
ok "OTAR-02c ... wire bytes ~1.0x the bundle, not 3x (<= size + 64 KiB)" \
   "[ \"\$(wire $RC_PATH)\" -le $((SIZE + 65536)) ]" "wire=$(wire $RC_PATH) size=$SIZE"

# stall_s 20: curl judges speed over a ~5 s sliding window, so the 1 MiB burst
# before the silence keeps it "fast" for ~5 s; 2 s below 1 KiB/s comes after that.
fresh r03 "{\"stall_after\": $MIB, \"stall_s\": 20, \"stall_count\": 1}"
run "$V1" "$RC"
ok "OTAR-03 a stall is detected by the stall limit (curl 28) and the fetch resumes" \
   "[ \"\$(rc)\" = 0 ] && [ \"\$(installed)\" = '$RC_SHA' ] && grep -q 'curl exit 28' '$C/out' && [ \"\$(wire $RC_PATH)\" -le $((SIZE + 65536)) ]" \
   "rc=$(rc) wire=$(wire $RC_PATH) out: $(out)"

echo "--- slot choice ---"
fresh r04 "{\"missing\": [\"/$RC/\"]}"
run "$V1" "$RC"
ok "OTAR-04 per-rc slot 404: the PROD bundle is installed, verified against the prod sidecar" \
   "[ \"\$(rc)\" = 0 ] && [ \"\$(installed)\" = '$PROD_SHA' ]" "rc=$(rc) out: $(out)"

fresh r05 "{\"refuse\": [\"/$RC/\"]}"
INSTENV="GA_OTA_MAX_ATTEMPTS=3"
run "$V1" "$RC"
INSTENV=""
ok "OTAR-05 per-rc slot network error: NO fallback - the prod slot is never asked" \
   "[ -z \"\$(reqs $PROD_PATH)\" ] && [ \"\$(n_installs)\" = 0 ]" "prod reqs: $(reqs $PROD_PATH | tr '\n' ';') out: $(out)"
ok "OTAR-05b ... it is retried (3 attempts) and gives up with rc 3" \
   "[ \"\$(rc)\" = 3 ] && grep -q 'after 3 attempt' '$C/out'" "rc=$(rc) out: $(out)"

for code in 503 403; do
  fresh "r05-$code" "{\"error\": [[$code, \"/$RC/\"]]}"
  INSTENV="GA_OTA_MAX_ATTEMPTS=2"
  run "$V1" "$RC"
  INSTENV=""
  ok "OTAR-05c per-rc slot answers HTTP $code: NO fallback (only a 404 means not staged), retried, rc 3" \
     "[ -z \"\$(reqs $PROD_PATH)\" ] && [ -z \"\$(reqs $PROD_PATH.sha256)\" ] && [ \"\$(n_installs)\" = 0 ] && [ \"\$(rc)\" = 3 ] && grep -q 'HTTP $code' '$C/out'" \
     "rc=$(rc) out: $(out)"
done

echo "--- integrity ---"
fresh r06
printf '%s  %s\n' "$PROD_SHA" "haos_ihost-$V1.raucb" > "$WORK/store/$RC_PATH.sha256"
INSTENV="GA_OTA_MAX_ATTEMPTS=2"
run "$V1" "$RC"
INSTENV=""
ok "OTAR-06 sha256 mismatch: never installed, rc 3" \
   "[ \"\$(n_installs)\" = 0 ] && [ \"\$(rc)\" = 3 ] && grep -q 'sha256 mismatch' '$C/out'" "rc=$(rc) out: $(out)"
ok "OTAR-06b ... no partial or bundle is left in staging" \
   "[ -z \"\$(ls -A '$C/stage' | grep -v -e '\\.sidecar\$' -e '\\.hdr\$' -e '\\.code\$' -e '\\.sha256\$')\" ]" "stage: $(ls -A "$C/stage" | tr '\n' ' ')"
ok "OTAR-06c ... the status says failed with the reason" \
   "grep -q '\"phase\":\"failed\"' '$C/gm/ga-rauc-install.status' && grep -q 'sha256 mismatch' '$C/gm/ga-rauc-install.status'" \
   "status: $(cat "$C/gm/ga-rauc-install.status" 2>/dev/null)"

fresh r07
NEWB="$WORK/newbuild.raucb"; head -c "$SIZE" /dev/urandom > "$NEWB"
NEW_SHA=$(sha "$NEWB")
printf '%s  %s\n' "$NEW_SHA" "haos_ihost-$V1.raucb" > "$WORK/newbuild.sha256"
cat > "$C/control.json" <<EOF
{"cut_after": $MIB, "cut_count": 1,
 "write_file": {"path": "$WORK/store/$RC_PATH.sha256", "content": "$NEW_SHA  haos_ihost-$V1.raucb\\n", "after_requests": 1}}
EOF
# the new build's bytes go in place before the second attempt: the control
# swaps the sidecar; the bundle itself is replaced here and served after the cut
cp "$NEWB" "$WORK/store/$RC_PATH.next"
( sh -c "while [ ! -s '$C/log' ]; do sleep 0.05; done; mv -f '$WORK/store/$RC_PATH.next' '$WORK/store/$RC_PATH'" & )
run "$V1" "$RC"
ok "OTAR-07 the build changed between attempts: the partial is dropped, the NEW build is installed" \
   "[ \"\$(rc)\" = 0 ] && [ \"\$(installed)\" = '$NEW_SHA' ] && grep -q 'belongs to another build' '$C/out'" "rc=$(rc) installed=$(installed) out: $(out)"

fresh r14 "{\"cut_after\": $MIB, \"cut_count\": 1, \"etag_suffix_after\": 1}"
run "$V1" "$RC"
ok "OTAR-14 the same bytes re-published (new ETag): If-Range is refused, the fetch restarts and installs" \
   "[ \"\$(rc)\" = 0 ] && [ \"\$(installed)\" = '$RC_SHA' ] && reqs $RC_PATH | sed -n 2p | grep -q '^200 bytes=$MIB- \"' && grep -q 'did not resume' '$C/out' && ! grep -q 'sha256 mismatch' '$C/out'" \
   "rc=$(rc) reqs: $(reqs $RC_PATH | tr '\n' ';') out: $(out)"

fresh r15 "{\"cut_after\": $MIB, \"cut_count\": 1, \"no_ranges\": true}"
run "$V1" "$RC"
ok "OTAR-15 a store without Range support: the refused resume drops the partial, the next attempt fetches it whole" \
   "[ \"\$(rc)\" = 0 ] && [ \"\$(installed)\" = '$RC_SHA' ] && grep -q 'did not resume' '$C/out'" "rc=$(rc) reqs: $(reqs $RC_PATH | tr '\n' ';') out: $(out)"

echo "--- the request survives ---"
fresh r08 "{\"stall_after\": $MIB, \"stall_s\": 60, \"stall_count\": 1}"
INSTENV="GA_OTA_STALL_S=50"
KILL_AFTER=4
run "$V1" "$RC"
KILL_AFTER=""; INSTENV=""
PART_SZ=$(stat -c %s "$C/stage/ga-rauc-install-$V1.raucb.part" 2>/dev/null || echo 0)
ok "OTAR-08 a killed run leaves the accepted request and its partial ($PART_SZ bytes)" \
   "state_present && [ \"\$(sed -n 1p '$C/state/request')\" = '$V1' ] && [ \"\$(sed -n 2p '$C/state/request')\" = '$RC' ] && [ \"\$(sed -n 3p '$C/state/request')\" -ge 1 ] && [ '$PART_SZ' -ge $MIB ]" \
   "state: $(tr '\n' '|' < "$C/state/request" 2>/dev/null) out: $(out)"
printf '{}\n' > "$C/control.json"; : > "$C/log"
run
ok "OTAR-08b ... a run with no new request resumes it from the partial and installs" \
   "[ \"\$(rc)\" = 0 ] && grep -q 'resuming accepted request' '$C/out' && [ \"\$(installed)\" = '$RC_SHA' ] && [ \"\$(wire $RC_PATH)\" -le $((SIZE - PART_SZ + 65536)) ]" \
   "rc=$(rc) wire=$(wire $RC_PATH) out: $(out)"

fresh r16 '{"refuse": [".sha256"]}'
INSTENV="GA_OTA_DEADLINE_S=2 GA_OTA_MAX_ATTEMPTS=40"
run "$V1" "$RC"
INSTENV=""
N16=$(grep -c 'retrying in' "$C/out")
ok "OTAR-16 the per-run deadline (by uptime) ends the retries long before the attempt limit" \
   "[ \"\$(rc)\" = 3 ] && grep -q 'deadline of 2s' '$C/out' && [ $N16 -lt 10 ]" "rc=$(rc) retries=$N16 out: $(out)"

fresh r17 '{"refuse": [".sha256"]}'
printf '%s\n%s\n%s\n' "$V1" "$RC" 5 > "$C/state/request"
run
ok "OTAR-17 attempts carry across runs (reboots): 5 used + 1 = the limit of 6, gives up" \
   "[ \"\$(rc)\" = 3 ] && grep -q 'after 6 attempt' '$C/out' && [ \"\$(grep -c 'downloading https.*sha256' '$C/out')\" = 1 ]" "rc=$(rc) out: $(out)"

fresh r18 '{"refuse": [".sha256"]}'
INSTENV="GA_OTA_BACKOFF_S=65 GA_OTA_MAX_ATTEMPTS=2"
run "$V1" "$RC"
INSTENV=""
python3 -I - "$C/statuslog" > "$WORK/hb.check" 2>&1 <<'PYEOF2'
import json, sys
text = open(sys.argv[1]).read()
dec = json.JSONDecoder(); i = 0; seen = []
while i < len(text):
    while i < len(text) and text[i].isspace(): i += 1
    if i >= len(text): break
    obj, i = dec.raw_decode(text, i); seen.append(obj)
ts = sorted({s["updated"] for s in seen if s["phase"] == "retrying"})
print("retrying updates:", ts)
sys.exit(0 if len(ts) >= 2 and ts[-1] - ts[0] >= 55 else 1)
PYEOF2
_hb=$?
ok "OTAR-18 a backoff pause rewrites the status (heartbeat <= 60 s; readers treat > 10 min as stale)" \
   "[ $_hb = 0 ]" "$(tr '\n' ' ' < "$WORK/hb.check")"

fresh r19
INSTENV="OTAR_RAUC_SLEEP=5 GA_OTA_HEARTBEAT_S=1"
run "$V1" "$RC"
INSTENV=""
python3 -I - "$C/statuslog" "$C/gm/ga-rauc-install.status" > "$WORK/hbi.check" 2>&1 <<'PYEOF2'
import json, sys
# snapshots + the FINAL file (the namespace ends right after the last write)
text = open(sys.argv[1]).read() + open(sys.argv[2]).read()
dec = json.JSONDecoder(); i = 0; seen = []
while i < len(text):
    while i < len(text) and text[i].isspace(): i += 1
    if i >= len(text): break
    obj, i = dec.raw_decode(text, i); seen.append(obj)
ts = sorted({s["updated"] for s in seen if s["phase"] == "installing"})
print("installing updates:", ts, "last phase:", seen[-1]["phase"] if seen else None)
sys.exit(0 if len(ts) >= 3 and seen and seen[-1]["phase"] == "rebooting" else 1)
PYEOF2
_hbi=$?
ok "OTAR-19 a long rauc install rewrites the status (heartbeat) and the writer stops with the install" \
   "[ $_hbi = 0 ] && [ \"\$(rc)\" = 0 ]" "$(tr '\n' ' ' < "$WORK/hbi.check") rc=$(rc)"

fresh r09
printf '%s\n' "$V1" > "$C/gm/ga-rauc-install-request"
printf '%s\n' "$RC" > "$C/gm/ga-rauc-install-request.rc"
cat > "$C/control.json" <<EOF
{"cut_after": $MIB, "cut_count": 1,
 "write_file": {"path": "$C/gm/ga-rauc-install-request", "content": "$V2\\n", "after_requests": 1}}
EOF
run
ok "OTAR-09 a new request supersedes a retrying run: $V2 is installed, not $V1" \
   "[ \"\$(rc)\" = 0 ] && [ \"\$(installed)\" = '$V2_SHA' ] && grep -q 'supersedes' '$C/out' && [ ! -e '$C/gm/ga-rauc-install-request' ]" \
   "rc=$(rc) installed=$(installed) out: $(out)"
ok "OTAR-09b ... and the old version's partial is removed" \
   "[ ! -e '$C/stage/ga-rauc-install-$V1.raucb.part' ]" "stage: $(ls -A "$C/stage" | tr '\n' ' ')"

fresh r10
cp "$WORK/store/$RC_PATH" "$C/stage/ga-rauc-install-$V1.raucb.part"
printf '%s\n' "$RC_SHA" > "$C/stage/ga-rauc-install-$V1.raucb.part.sha256"
run "$V1" "$RC"
ok "OTAR-10 a complete partial: the store answers 416, the partial is verified and installed" \
   "[ \"\$(rc)\" = 0 ] && [ \"\$(installed)\" = '$RC_SHA' ] && [ \"\$(wire $RC_PATH)\" = 0 ] && reqs $RC_PATH | grep -q '^416 '" \
   "rc=$(rc) reqs: $(reqs $RC_PATH | tr '\n' ';') out: $(out)"

fresh r11 '{"missing": [".raucb"]}'
run "$V1" "$RC"
ok "OTAR-11 not staged in either slot: permanent - rc 3 after ONE attempt, nothing installed" \
   "[ \"\$(rc)\" = 3 ] && grep -q 'after 1 attempt' '$C/out' && [ \"\$(n_installs)\" = 0 ] && grep -q '\"phase\":\"failed\"' '$C/gm/ga-rauc-install.status'" \
   "rc=$(rc) out: $(out)"

echo "--- the status file (seam to ga_manager) ---"
# OTAR-12: the snapshots of the stall case (r03) must hold a downloading phase
C="$WORK/case/r03"
python3 -I - "$HERE/fixtures" "$C/statuslog" "$C/gm/ga-rauc-install.status" "$SIZE" > "$WORK/status.check" 2>&1 <<'PYEOF'
import json, sys, pathlib
fixdir, snaps, final, size = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4])
fixtures = sorted(pathlib.Path(fixdir).glob("status-*.json"))
if not fixtures:
    print("no fixtures"); sys.exit(1)
ref = json.loads(fixtures[0].read_text())
for f in fixtures:
    d = json.loads(f.read_text())
    if set(d) != set(ref):
        print(f"fixture {f.name} has other keys"); sys.exit(1)
def typ(v): return "null" if v is None else type(v).__name__
seen = []
dec = json.JSONDecoder()
text = pathlib.Path(snaps).read_text() + pathlib.Path(final).read_text()
i = 0
while i < len(text):
    while i < len(text) and text[i].isspace(): i += 1
    if i >= len(text): break
    obj, i = dec.raw_decode(text, i)
    seen.append(obj)
if not seen:
    print("no status written"); sys.exit(1)
for s in seen:
    if set(s) != set(ref):
        print("keys differ:", sorted(set(s) ^ set(ref))); sys.exit(1)
    for k in ("schema", "attempt", "max_attempts", "updated"):
        if typ(s[k]) != "int":
            print("type", k, typ(s[k])); sys.exit(1)
    for k in ("bytes", "total", "next_retry_at"):
        if typ(s[k]) not in ("int", "null"):
            print("type", k, typ(s[k])); sys.exit(1)
    if s["schema"] != 1:
        print("schema", s["schema"]); sys.exit(1)
dl = [s for s in seen if s["phase"] == "downloading" and (s["bytes"] or 0) > 0 and s["total"] == size]
phases = sorted({s["phase"] for s in seen})
print("snapshots", len(seen), "phases", phases, "downloading-with-bytes", len(dl))
sys.exit(0 if dl and "retrying" in phases and seen[-1]["phase"] == "rebooting" else 1)
PYEOF
_st=$?
ok "OTAR-12 status: schema-1 JSON with the fixture's keys and types; downloading (bytes, total=$SIZE), retrying, rebooting" \
   "[ $_st = 0 ]" "$(tr '\n' ' ' < "$WORK/status.check")"

echo "--- units ---"
ok "OTAR-13 ga-rauc-install.service has no fixed start timeout" \
   "grep -qx 'TimeoutStartSec=infinity' '$UNITS/ga-rauc-install.service'"
ok "OTAR-13b the boot re-arm unit starts the ONE install unit when a request is accepted" \
   "grep -qx 'ConditionPathExists=/mnt/data/ga-ota/request' '$UNITS/ga-rauc-install-resume.service' && grep -qx 'ExecStart=/usr/bin/systemctl start --no-block ga-rauc-install.service' '$UNITS/ga-rauc-install-resume.service' && [ \"\$(readlink '$UNITS/multi-user.target.wants/ga-rauc-install-resume.service')\" = ../ga-rauc-install-resume.service ]"

echo "--- delta payload (ADR-0056) ---"
RUNREL=BOSv1.6.1
DRC_PATH="releases/$V1/$RC/haos_ihost-$V1.delta-from-$RUNREL.raucb"
mkdir -p "$WORK/store0/$(dirname "$DRC_PATH")"
head -c $((SIZE / 8)) /dev/urandom > "$WORK/store0/$DRC_PATH"
printf '%s  %s\n' "$(sha "$WORK/store0/$DRC_PATH")" "haos_ihost-$V1.delta-from-$RUNREL.raucb" > "$WORK/store0/$DRC_PATH.sha256"
DRC_SHA=$(sha "$WORK/store0/$DRC_PATH")
dfresh() { fresh "$@"; printf '%s\n' "$RUNREL" > "$C/ga-release"; cp -a "$WORK/store0/$(dirname "$DRC_PATH")/." "$WORK/store/$(dirname "$DRC_PATH")/"; }
djson() { python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d["payload"], d["fallback_reason"], d["running_release"])' "$C/gm/ga-rauc-install.delta.json" 2>&1; }

dfresh d01
run "$V1" "$RC"
ok "OTAR-D01 delta staged for the running release: only the delta is installed (rc 0, one install)" \
   "[ \"\$(rc)\" = 0 ] && [ \"\$(installed)\" = '$DRC_SHA' ] && [ \"\$(n_installs)\" = 1 ] && [ \"\$(djson)\" = 'delta  $RUNREL' ] && [ -z \"\$(reqs $RC_PATH)\" ]" "rc=$(rc) inst=$(installed) json=$(djson) out: $(out)"
ok "OTAR-D01b ... the wire carried the delta, not the full bundle" "[ \"\$(wire $DRC_PATH)\" -le $((SIZE / 8 + 65536)) ] && [ -z \"\$(wire $RC_PATH)\" -o \"\$(wire $RC_PATH)\" = 0 ]" "delta=$(wire $DRC_PATH) full=$(wire $RC_PATH)"

fresh d02; rm -f "$WORK/store/$DRC_PATH" "$WORK/store/$DRC_PATH.sha256"; printf '%s\n' "$RUNREL" > "$C/ga-release"
run "$V1" "$RC"
ok "OTAR-D02 no delta staged (404): the FULL bundle is installed at once, reason no_delta" \
   "[ \"\$(rc)\" = 0 ] && [ \"\$(installed)\" = '$RC_SHA' ] && [ \"\$(n_installs)\" = 1 ] && [ \"\$(djson)\" = 'full no_delta $RUNREL' ]" "rc=$(rc) json=$(djson) out: $(out)"

dfresh d03; printf 'base_mismatch\n' > "$C/delta_hook_reason"
run "$V1" "$RC"
ok "OTAR-D03 the hook refuses the delta (base_mismatch): FULL bundle installed in the same run, loudly" \
   "[ \"\$(rc)\" = 0 ] && [ \"\$(n_installs)\" = 2 ] && [ \"\$(installed | sed -n 1p)\" = '$DRC_SHA' ] && [ \"\$(installed | sed -n 2p)\" = '$RC_SHA' ] && [ \"\$(djson)\" = 'full base_mismatch $RUNREL' ] && grep -q 'WARNING: DELTA FALLBACK (base_mismatch)' '$C/out'" "rc=$(rc) inst=$(installed | tr '\n' ' ') json=$(djson) out: $(out)"
ok "OTAR-D03b ... the refusal is remembered; the delta bundle file is removed from staging" \
   "[ -f '$C/state/delta-failed.$V1.$RC.$RUNREL' ] && [ ! -e '$C/stage/ga-rauc-install-$V1.delta.raucb' ]" "state: $(ls "$C/state" | tr '\n' ' ')"
rm -f "$C/delta_hook_reason"; : > "$C/calls"; : > "$C/log"
run "$V1" "$RC"
ok "OTAR-D04 the same (version, release) again: the refused delta is NOT tried again, full installed" \
   "[ \"\$(rc)\" = 0 ] && [ \"\$(n_installs)\" = 1 ] && [ \"\$(installed)\" = '$RC_SHA' ] && [ -z \"\$(reqs $DRC_PATH)\" ] && [ \"\$(djson | cut -d' ' -f1)\" = full ] && grep -q previously_failed '$C/gm/ga-rauc-install.delta.json'" "rc=$(rc) json=$(djson) out: $(out)"

# Odoo #1277 / ADR-0047: an unverified bootloader write (the hook keeps ga-bootloader-guard's marker after exit 14).
# BOUND: one write round per request - no delta -> full second round, no new install for 6 h (while the marker
# belongs to the running boot); a marker of an earlier boot or an old one ends the lockout.
# The production scripts take no marker, boot id or guard path from the environment: the test runs COPIES with
# the literals replaced (the guard with the marker/boot-id paths, the installer with the guard's path).
GUARD_LIVE="$EXT/usr/libexec/ga-bootloader-guard"
INSTALLER_LIVE="$INSTALLER"
grep -q '^M=/mnt/data/ga-bootloader-unverified$' "$GUARD_LIVE" && grep -q '^GUARD_BIN=/usr/libexec/ga-bootloader-guard$' "$INSTALLER_LIVE" \
  || { echo "FATAL: the guard literals are not where the test replaces them"; exit 1; }
! grep -q 'GA_BL_\|GA_BOOTLOADER_GUARD' "$GUARD_LIVE" "$INSTALLER_LIVE" || { echo "FATAL: an environment seam is back in the guard or the installer"; exit 1; }
blenv() {  # per case: marker + boot id in the case dir; the installer copy points at the guard copy
  sed -e "s#^M=.*#M=$C/bl-marker#" -e "s#^B=.*#B=$C/boot-id#" "$GUARD_LIVE" > "$C/guard"; chmod +x "$C/guard"
  sed -e "s#^GUARD_BIN=.*#GUARD_BIN=$C/guard#" "$INSTALLER_LIVE" > "$C/installer"
  printf 'boot-A\n' > "$C/boot-id"
  INSTALLER="$C/installer"
}
status_err() { python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["error"])' "$C/gm/ga-rauc-install.status" 2>&1; }
dfresh d16; blenv; : > "$C/set_marker"
run "$V1" "$RC"
ok "OTAR-D16 the install fails and the hook left its marker: NO delta->full second round (one install), rc 5, status says why, the staged bundle and the request stay" \
   "[ \"\$(rc)\" = 5 ] && [ \"\$(n_installs)\" = 1 ] && [ \"\$(installed)\" = '$DRC_SHA' ] && status_err | grep -q 'bootloader write not verified' && grep -q 'no second install round' '$C/out' && [ -f '$C/stage/ga-rauc-install-$V1.delta.raucb' ] && state_present" "rc=$(rc) n=$(n_installs) err=$(status_err) stage=$(ls "$C/stage" | tr '\n' ' ') out: $(out)"
dfresh d17; blenv; printf 'boot_id=boot-A\nsince=%s\n' "$(date +%s)" > "$C/bl-marker"
head -c 2048 /dev/urandom > "$C/stage/ga-rauc-install-$V1.raucb"; head -c 1024 /dev/urandom > "$C/stage/ga-rauc-install-$V1.raucb.part"
S1="$(sha "$C/stage/ga-rauc-install-$V1.raucb")"; S2="$(sha "$C/stage/ga-rauc-install-$V1.raucb.part")"
run "$V1" "$RC"
ok "OTAR-D17 a young marker of THIS boot: no install is started (rc 5, zero installs), status says the lockout" \
   "[ \"\$(rc)\" = 5 ] && [ \"\$(n_installs)\" = 0 ] && status_err | grep -q 'no new install before' " "rc=$(rc) n=$(n_installs) err=$(status_err) out: $(out)"
ok "OTAR-D17b ... NO download starts (the store saw no request at all)" "[ ! -s '$C/log' ]" "server log: $(head -c 300 "$C/log")"
ok "OTAR-D17c ... an already downloaded bundle and a partial file are NOT deleted (bytes unchanged), the request stays" \
   "[ \"\$(sha '$C/stage/ga-rauc-install-$V1.raucb')\" = '$S1' ] && [ \"\$(sha '$C/stage/ga-rauc-install-$V1.raucb.part')\" = '$S2' ] && state_present" "stage: $(ls "$C/stage" | tr '\n' ' ')"
dfresh d18; blenv; printf 'boot_id=boot-OLD\nsince=%s\n' "$(date +%s)" > "$C/bl-marker"
run "$V1" "$RC"
ok "OTAR-D18a a marker of an EARLIER boot (power cut, the device booted since): the install goes ahead" \
   "[ \"\$(rc)\" = 0 ] && [ \"\$(n_installs)\" = 1 ]" "rc=$(rc) n=$(n_installs) out: $(out)"
dfresh d18b; blenv; printf 'boot_id=boot-A\nsince=1\n' > "$C/bl-marker"
run "$V1" "$RC"
ok "OTAR-D18b an OLD marker of this boot (older than the 6 h lockout): the install goes ahead" \
   "[ \"\$(rc)\" = 0 ] && [ \"\$(n_installs)\" = 1 ]" "rc=$(rc) n=$(n_installs) out: $(out)"
INSTALLER="$INSTALLER_LIVE"; INSTENV=""

python3 -I -c 'import json,sys
ref=json.load(open(sys.argv[1])); got=json.load(open(sys.argv[2]))
ok=set(ref)==set(got) and all(type(ref[k])==type(got[k]) for k in ref) and got["schema"]==1
print("keys", sorted(set(ref)^set(got))); sys.exit(0 if ok else 1)' "$HERE/fixtures/delta-info-fallback.json" "$C/gm/ga-rauc-install.delta.json" > "$WORK/dj.check" 2>&1
ok "OTAR-D10 delta.json has exactly the fixture's keys and types (the seam to ga_manager)" "[ $? = 0 ]" "$(cat "$WORK/dj.check")"

dfresh d05
printf '%s  %s\n' "$PROD_SHA" "haos_ihost-$V1.delta-from-$RUNREL.raucb" > "$WORK/store/$DRC_PATH.sha256"
INSTENV="GA_OTA_DELTA_ATTEMPTS=2"
run "$V1" "$RC"
INSTENV=""
ok "OTAR-D05 a delta whose bytes do not match its sidecar is never installed; FULL follows (fetch_failed)" \
   "[ \"\$(rc)\" = 0 ] && [ \"\$(n_installs)\" = 1 ] && [ \"\$(installed)\" = '$RC_SHA' ] && [ \"\$(djson)\" = 'full fetch_failed $RUNREL' ] && grep -q 'sha256 mismatch' '$C/out'" "rc=$(rc) json=$(djson) out: $(out)"

dfresh d06; : > "$C/delta_info_fail"
run "$V1" "$RC"
ok "OTAR-D06 rauc refuses the delta bundle (signature/format): FULL follows (delta_bundle_refused)" \
   "[ \"\$(rc)\" = 0 ] && [ \"\$(n_installs)\" = 1 ] && [ \"\$(installed)\" = '$RC_SHA' ] && [ \"\$(djson)\" = 'full delta_bundle_refused $RUNREL' ]" "rc=$(rc) json=$(djson) out: $(out)"

dfresh d07
INSTENV="GA_OTA_DELTA=0"
run "$V1" "$RC"
INSTENV=""
ok "OTAR-D07 GA_OTA_DELTA=0: the delta is never requested" \
   "[ \"\$(rc)\" = 0 ] && [ \"\$(installed)\" = '$RC_SHA' ] && [ -z \"\$(reqs $DRC_PATH)\" ] && [ \"\$(djson | cut -d' ' -f1-2)\" = 'full disabled' ]" "rc=$(rc) json=$(djson)"

fresh d08
run "$V1" "$RC"
ok "OTAR-D08 no readable running release: no delta (running_release_unknown), full installed" \
   "[ \"\$(rc)\" = 0 ] && [ \"\$(installed)\" = '$RC_SHA' ] && [ \"\$(djson | cut -d' ' -f1-2)\" = 'full running_release_unknown' ]" "rc=$(rc) json=$(djson)"

dfresh d09; printf 'target_mismatch\n' > "$C/delta_hook_reason"; : > "$C/full_install_fails"
run "$V1" "$RC"
ok "OTAR-D09 delta refused AND the full install fails: rc 5, failed status, no loop (2 installs at most)" \
   "[ \"\$(rc)\" = 5 ] && [ \"\$(n_installs)\" = 2 ] && grep -q '\"phase\":\"failed\"' '$C/gm/ga-rauc-install.status'" "rc=$(rc) inst=$(n_installs) out: $(out)"

# ── the review findings of 2026-12-10 (S1-S3) ───────────────────────────────
DSC="delta-from-$RUNREL.raucb.sha256"
ok "OTAR-D02b no delta staged is the NORMAL case: no WARNING, no 'delta fallback' in the reboot reason" \
   "grep -q 'REBOOT REASON' '$WORK/case/d02/out' && ! grep -qi 'delta fallback\|WARNING.*delta' '$WORK/case/d02/out'" "$(grep -i 'delta fallback\|WARNING.*delta' "$WORK/case/d02/out" | tr '\n' ';')"

# S1: the probe (the delta's sidecar) gets ONE try for anything but a clean answer
for _f in "d11 {\"error\":[[503,\"$DSC\"]]}" "d11r {\"refuse\":[\"$DSC\"]}"; do
  dfresh "${_f%% *}" "${_f#* }"
  run "$V1" "$RC"
  ok "OTAR-D11 transient error on the delta probe (${_f%% *}): one try, then FULL without a pause" \
     "[ \"\$(rc)\" = 0 ] && [ \"\$(installed)\" = '$RC_SHA' ] && [ \"\$(reqs $DSC | wc -l)\" = 1 ] && ! grep -q 'retrying in' '$C/out' && [ \"\$(djson)\" = 'full probe_failed $RUNREL' ]" "rc=$(rc) probes=$(reqs "$DSC" | wc -l) json=$(djson) out: $(out)"
done

# S2a: a delta download cut by a reboot resumes
dfresh d12 '{"stall_after": 262144, "stall_s": 60, "stall_count": 1}'
INSTENV="GA_OTA_STALL_S=50"; KILL_AFTER=4
run "$V1" "$RC"
INSTENV=""; KILL_AFTER=""
D_PART=$(stat -c %s "$C/stage/ga-rauc-install-$V1.delta.raucb.part" 2>/dev/null || echo 0)
printf '{}\n' > "$C/control.json"; : > "$C/log"
run
ok "OTAR-D12 a killed delta download resumes from its partial ($D_PART bytes) in the next run" \
   "[ \"\$(rc)\" = 0 ] && [ '$D_PART' -ge 200000 ] && [ \"\$(installed)\" = '$DRC_SHA' ] && reqs $DRC_PATH | grep -q '^206 bytes=$D_PART-' && [ \"\$(wire $DRC_PATH)\" -le $((SIZE / 8 - D_PART + 65536)) ]" "rc=$(rc) part=$D_PART reqs=$(reqs "$DRC_PATH" | tr '\n' ';') out: $(out)"
# ... also when the first probe after the boot finds no network yet
dfresh d12b '{"stall_after": 262144, "stall_s": 60, "stall_count": 1}'
INSTENV="GA_OTA_STALL_S=50"; KILL_AFTER=4
run "$V1" "$RC"
INSTENV=""; KILL_AFTER=""
printf '{"refuse":["%s"]}\n' "$DSC" > "$C/control.json"; : > "$C/log"
( sleep 2; printf '{}\n' > "$C/control.json" ) &
run
wait
ok "OTAR-D12b ... a failed probe does not throw a delta partial away" \
   "[ \"\$(rc)\" = 0 ] && [ \"\$(installed)\" = '$DRC_SHA' ] && grep -q 'retrying in' '$C/out' && reqs $DRC_PATH | grep -q '^206 '" "rc=$(rc) inst=$(installed) reqs=$(reqs "$DRC_PATH" | tr '\n' ';') out: $(out)"

# S2b: the fallback must not re-arm the attempt limit of the full bundle
dfresh d13 '{"error":[[503,"haos_ihost-18.4.1.6.raucb.sha256"]],"missing":["delta-from"]}'
printf '%s\n%s\n%s\n' "$V1" "$RC" 5 > "$C/state/request"
run
ok "OTAR-D13 5 full attempts used before the reboot + 1 = the limit of 6, also with a delta probe first" \
   "[ \"\$(rc)\" = 3 ] && grep -q 'after 6 attempt' '$C/out' && [ \"\$(reqs haos_ihost-$V1.raucb.sha256 | wc -l)\" = 1 ]" "rc=$(rc) full probes=$(reqs haos_ihost-$V1.raucb.sha256 | wc -l) out: $(out)"
dfresh d13b '{"stall_after": 1048576, "stall_s": 60, "stall_count": 1, "missing":["delta-from"]}'
INSTENV="GA_OTA_STALL_S=50"; KILL_AFTER=4
run "$V1" "$RC"
INSTENV=""; KILL_AFTER=""
D13S="$(tr '\n' '|' < "$C/state/request" 2>/dev/null)"
printf '{}\n' > "$C/control.json"; : > "$C/log"
run
ok "OTAR-D13b a reboot during the FULL download: the decision against the delta is kept, the full partial resumes" \
   "[ \"\$(rc)\" = 0 ] && [ \"\$(installed)\" = '$RC_SHA' ] && [ -z \"\$(reqs $DSC)\" ] && reqs $RC_PATH | grep -q '^206 ' && [ \"\$(djson)\" = 'full no_delta $RUNREL' ]" "rc=$(rc) state=$D13S json=$(djson) delta probes=$(reqs "$DSC" | wc -l) out: $(out)"
dfresh d13c '{"cut_after": 65536, "cut_count": 1}'
printf '%s\n%s\n%s\n%s\n' "$V1" "$RC" 0 5 > "$C/state/request"
run
ok "OTAR-D13c the delta attempts carry across reboots: 5 used + 1 = its limit of 6, then FULL" \
   "[ \"\$(rc)\" = 0 ] && [ \"\$(installed)\" = '$RC_SHA' ] && [ \"\$(reqs $DRC_PATH | wc -l)\" = 1 ] && [ \"\$(djson)\" = 'full fetch_failed $RUNREL' ]" "rc=$(rc) delta reqs=$(reqs "$DRC_PATH" | wc -l) json=$(djson) out: $(out)"

# S2c: a delta in the PROD slot is another release than the requested one
dfresh d14
DPROD_PATH="releases/$V1/haos_ihost-$V1.delta-from-$RUNREL.raucb"
mv "$WORK/store/$DRC_PATH" "$WORK/store/$DPROD_PATH"; mv "$WORK/store/$DRC_PATH.sha256" "$WORK/store/$DPROD_PATH.sha256"
run "$V1" "$RC"
ok "OTAR-D14 per-rc slot without a delta, prod slot with one: the REQUESTED release's full bundle is installed" \
   "[ \"\$(rc)\" = 0 ] && [ \"\$(installed)\" = '$RC_SHA' ] && [ \"\$(djson)\" = 'full no_delta $RUNREL' ] && [ -z \"\$(reqs $DPROD_PATH)\$(reqs $DPROD_PATH.sha256)\" ]" "rc=$(rc) inst=$(installed) (delta: $DRC_SHA) json=$(djson)"
dfresh d14b
mv "$WORK/store/$DRC_PATH" "$WORK/store/$DPROD_PATH"; mv "$WORK/store/$DRC_PATH.sha256" "$WORK/store/$DPROD_PATH.sha256"
run "$V1"
ok "OTAR-D14b ... a request for the prod release itself still uses the prod slot's delta" \
   "[ \"\$(rc)\" = 0 ] && [ \"\$(installed)\" = '$DRC_SHA' ]" "rc=$(rc) inst=$(installed) json=$(djson) out: $(out)"

# S3: the refusal belongs to the refused FILE, not to its name
dfresh d15; printf 'base_mismatch\n' > "$C/delta_hook_reason"; : > "$C/state/delta-failed.18.4.1.2.prod.BOSv1.6.0"
run "$V1" "$RC"
rm -f "$C/delta_hook_reason"; : > "$C/calls"; : > "$C/log"
head -c $((SIZE / 8)) /dev/urandom > "$WORK/store/$DRC_PATH"; FIX_SHA=$(sha "$WORK/store/$DRC_PATH")
printf '%s  %s\n' "$FIX_SHA" "$(basename "$DRC_PATH")" > "$WORK/store/$DRC_PATH.sha256"
run "$V1" "$RC"
ok "OTAR-D15 a corrected delta under the same name IS tried, and the markers are gone afterwards" \
   "[ \"\$(rc)\" = 0 ] && [ \"\$(installed)\" = '$FIX_SHA' ] && [ \"\$(djson)\" = 'delta  $RUNREL' ] && ! ls '$C/state' | grep -q delta-failed" "rc=$(rc) inst=$(installed) state=$(ls "$C/state" | tr '\n' ' ') json=$(djson) out: $(out)"

# coverage (rule 9): every case must have actually run the installer
ran=0; for d in "$WORK"/case/*; do [ -s "$d/out" ] && ran=$((ran+1)); done
ok "OTAR-99 all 41 cases ran the installer" "[ $ran = 41 ]" "ran=$ran"

echo "--- ota_resume: $pass passed, $fail failed ---"
[ "$fail" = 0 ]
