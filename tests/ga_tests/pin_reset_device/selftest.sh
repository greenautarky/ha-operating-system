#!/bin/sh
# Host-side selftest of pin_reset_device (PRST): the LIVE suite against stubs of curl, docker,
# openssl and a fake device tree. Known-good (site 2.17.3) must PASS; the old behaviour (reset
# disabled, 2.17.2) and every broken state must FAIL the named check; without the flag: SKIP.
# The device's jq is built without ONIGURUMA (found on K31, 2026-12-16): a regex function works in CI
# and fails on the device. Keep test.sh free of them.
if grep -nE '(\||^|\()[[:space:]]*(test|match|sub|gsub|scan|capture)\("' "$(dirname "$0")/test.sh"; then
  echo "FAIL: test.sh uses a jq regex function - the device jq has no ONIGURUMA"; exit 1
fi
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/../lib/devsuite_selftest.sh"
ds_init
F="$W/f"; D="$W/dev"; mkdir -p "$F" "$D/cc/greenautarky_site" "$D/sec"
# fake state in $D: users (one line "<user> <password>"), notes, log
cat > "$W/bin/curl" <<'STUB'
#!/bin/sh
url=""; for a; do case "$a" in http*) url="$a" ;; esac; done
body=""; case " $* " in *" -d @- "*) body=$(cat) ;; esac
mode=$(cat "$FAKE/mode")
case "$url" in
  *ga_remote_login*) cat "$FAKE/login" ;;
  */auth/login_flow) echo '{"flow_id":"f1"}' ;;
  */auth/login_flow/f1)
    u=$(printf '%s' "$body" | jq -r .username); p=$(printf '%s' "$body" | jq -r .password)
    if grep -qxF "$u $p" "$DEV/users" 2>/dev/null; then echo '{"result":"code123"}'; else echo '{"errors":{"base":"invalid_auth"}}'; fi ;;
  */password_reset/users)
    if [ "$mode" = hup ]; then p=$PPID; top=""; while [ "$p" -gt 1 ]; do
        tr '\0' ' ' < /proc/$p/cmdline 2>/dev/null | grep -q 'pin_reset_device/test.sh' && top=$p
        p=$(sed -n 's/^PPid:[[:space:]]*//p' /proc/$p/status); done
      [ -n "$top" ] && kill -HUP "$top"; sleep 1; fi
    if [ "$mode" = old ]; then printf '{"code":"password_reset_disabled"}\n403\n'; exit 0; fi
    printf '%s' "$body" | jq -e '.pin=="123456"' >/dev/null || { printf '{}\n401\n'; exit 0; }
    printf '{"status":"ok","users":[{"name":"x","username":"%s"}]}\n200\n' "$(cut -d' ' -f1 "$DEV/users" | head -1)" ;;
  */password_reset)
    if [ "$mode" = old ]; then printf '{"code":"password_reset_disabled"}\n403\n'; exit 0; fi
    u=$(printf '%s' "$body" | jq -r .username); np=$(printf '%s' "$body" | jq -r .new_password)
    oldp=$(cut -d' ' -f2 "$DEV/users" | head -1)
    echo "$u $np" > "$DEV/users"
    if [ "$mode" != nonote ]; then
      jq -s add "$DEV/notes" - > "$DEV/notes.n" <<NOTE
{"n1":{"notification_id":"n1","message":"Your password was reset on 2026-12-16 10:00. If this was not you, contact support."}}
NOTE
      mv "$DEV/notes.n" "$DEV/notes"
    fi
    uid=uid-1; [ "$mode" = otheruser ] && uid=uid-9
    [ "$mode" = noaudit ] || echo "WARNING greenautarky_site GA-AUDIT password_reset action=reset outcome=ok user_id=$uid source=192.0.2.7 time=2026-12-16T10:00:00+00:00" >> "$DEV/log"
    [ "$mode" = leak ] && echo "INFO greenautarky_site new_password=$np" >> "$DEV/log"
    [ "$mode" = leakpin ] && echo "INFO aiohttp.access POST body pin=123456" >> "$DEV/log"
    [ "$mode" = hexid ] && echo "INFO other id=4a123456b9 ok" >> "$DEV/log"
    [ "$mode" = leakuser ] && echo "INFO somewhere user=$u" >> "$DEV/log"
    [ "$mode" = leakold ] && echo "DEBUG somewhere.else old=$oldp" >> "$DEV/log"
    printf '{"status":"ok"}\n200\n' ;;
  */services/persistent_notification/dismiss)
    id=$(printf '%s' "$*" | sed -n 's/.*"notification_id":"\([^"]*\)".*/\1/p')
    jq --arg i "$id" 'del(.[$i])' "$DEV/notes" > "$DEV/notes.n" && mv "$DEV/notes.n" "$DEV/notes"; echo '[]' ;;
  *) exit 22 ;;
esac
STUB
cat > "$W/bin/docker" <<'STUB'
#!/bin/sh
case "$1" in
  logs) cat "$DEV/log" 2>/dev/null; exit 0 ;;
  exec) ;;
  *) exit 0 ;;
esac
in=$(cat); cmd=$(printf '%s' "$in" | tail -n 1)
case "$cmd" in
  *config/auth/create*) [ "$(cat "$FAKE/create")" = ok ] && echo '{"user":{"id":"uid-1"}}' || echo '{"error":"x"}' ;;
  *auth_provider/homeassistant/create*) printf '%s %s\n' "$(printf '%s' "$cmd" | jq -r .username)" "$(printf '%s' "$cmd" | jq -r .password)" > "$DEV/users"; echo '{}' ;;
  *config/auth/delete*) [ -e "$FAKE/nodelete" ] || : > "$DEV/users"; echo '{}' ;;
  *config/auth/list*) [ -s "$DEV/users" ] && echo '[{"id":"uid-1"}]' || echo '[]' ;;
  *persistent_notification/get*) cat "$DEV/notes" ;;
esac
STUB
printf '#!/bin/sh\ncat >/dev/null; printf "sig"\n' > "$W/bin/openssl"
chmod +x "$W/bin/"*
printf 'c2VjcmV0c2VjcmV0c2VjcmV0c2VjcmV0c2VjcmV0c2VjcmV0' > "$F/secret"
good() { rm -f "$F/nodelete"; echo good > "$F/mode"; echo ok > "$F/create"
  printf '<script>{"access_token": "tok-123", "x": 1}</script>' > "$F/login"
  rm -rf "$D"; mkdir -p "$D/cc/greenautarky_site" "$D/sec"; : > "$D/users"; echo '{}' > "$D/notes"
  echo '{"version":"2.17.3"}' > "$D/cc/greenautarky_site/manifest.json"; printf '123-456\n' > "$D/sec/onboarding_pin"; cp "$F/secret" "$D/sec/console_login_secret"; }
run() { ds_run pin_reset_device FAKE="$F" DEV="$D" GA_TEST_DESTRUCTIVE="${1:-1}" GA_PRST_BASE=http://127.0.0.1:80 \
  GA_PRST_CC_DIR="$D/cc" GA_PRST_SECRETS_DIR="$D/sec"; }
ALL="PRST-01 PRST-02 PRST-03 PRST-04 PRST-05 PRST-06 PRST-07 PRST-08"

echo "== known-good (site 2.17.3)"
good; run; for i in $ALL; do ds_expect "$i" PASS "forgot password -> PIN reset -> new password logs in"; done
echo "== 2.17.2 behaviour: the reset is switched off (403 password_reset_disabled)"
good; echo old > "$F/mode"; echo '{"version":"2.17.2"}' > "$D/cc/greenautarky_site/manifest.json"; run
ds_expect PRST-01 FAIL "old site version"; ds_expect PRST-02 PASS "the disposable resident is still created"
for i in PRST-03 PRST-04 PRST-05 PRST-06 PRST-07; do ds_expect "$i" FAIL "403: nothing was reset"; done
ds_expect PRST-08 PASS "the resident is cleaned up even when the reset failed"
echo "== must-fail, one property each"
good; echo nonote > "$F/mode"; run; ds_expect PRST-06 FAIL "no notification for the residents"; ds_expect PRST-05 PASS "reset itself works"
good; echo noaudit > "$F/mode"; run; ds_expect PRST-07 FAIL "no audit line"
good; echo leak > "$F/mode"; run; ds_expect PRST-07 FAIL "a password in the Core log"
good; : > "$F/nodelete"; run; ds_expect PRST-08 FAIL "the disposable resident is left behind"
good; echo old > "$F/mode"; : > "$F/nodelete"; echo '{"version":"2.17.2"}' > "$D/cc/greenautarky_site/manifest.json"; run
ds_expect PRST-08 FAIL "resident left behind AND the reset failed (no login can vouch for the delete)"
good; echo leakpin > "$F/mode"; run; ds_expect PRST-07 FAIL "the PIN on a line that is not a greenautarky line"
good; echo leakold > "$F/mode"; run; ds_expect PRST-07 FAIL "the OLD password in the log"
good; echo otheruser > "$F/mode"; run; ds_expect PRST-07 FAIL "audit line names another user id"
good; echo nonote > "$F/mode"; echo '{"old1":{"notification_id":"old1","message":"Your password was reset on 2026-12-01 09:00. If this was not you, contact support."}}' > "$D/notes"; run
ds_expect PRST-06 FAIL "only a notification of an EARLIER run exists"
good; echo hexid > "$F/mode"; run; ds_expect PRST-07 PASS "the PIN digits inside a hex id are not a leak"
good; echo leakuser > "$F/mode"; run; ds_expect PRST-07 FAIL "the typed username in the log"
echo "== interrupted (HUP) between create and delete: the resident is removed by the trap"
good; echo hup > "$F/mode"; run
if [ ! -s "$D/users" ]; then DS_PASS=$((DS_PASS + 1)); echo "  ok    resident removed after HUP"; else DS_FAIL=$((DS_FAIL + 1)); echo "  FAIL  resident left after HUP: $(cat "$D/users")"; fi
echo "== dismiss: the run removes the notice it created, never an older one"
good; echo '{"old1":{"notification_id":"old1","message":"x"}}' > "$D/notes"; run; ds_expect PRST-06 PASS "a new notification next to an old one"
[ "$(jq -r 'keys|join(",")' "$D/notes")" = old1 ] && { DS_PASS=$((DS_PASS + 1)); echo "  ok    own notice dismissed, the older one kept"; } || { DS_FAIL=$((DS_FAIL + 1)); echo "  FAIL  notifications left: $(cat "$D/notes")"; }
good; echo broken > "$F/create"; run; for i in PRST-02 PRST-03 PRST-04 PRST-05 PRST-06 PRST-07 PRST-08; do ds_expect "$i" FAIL "no resident: nothing proven, never a pass"; done
good; printf '<html>no token</html>' > "$F/login"; run; ds_expect PRST-02 FAIL "no token: nothing proven"
good; rm -f "$D/sec/onboarding_pin"; run; ds_expect PRST-02 FAIL "no PIN readable: nothing changed"
echo "== not destructive: everything skipped, nothing touched"
good; run 0; for i in $ALL; do ds_expect "$i" SKIP "flag not set"; done
[ ! -s "$D/users" ] && { DS_PASS=$((DS_PASS + 1)); echo "  ok    nothing touched without the flag"; } || { DS_FAIL=$((DS_FAIL + 1)); echo "  FAIL  touched without the flag"; }
ds_done
