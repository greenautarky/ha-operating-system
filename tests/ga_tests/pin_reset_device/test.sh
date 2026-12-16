#!/bin/sh
# pin_reset_device - a resident who forgot the password gets back in with the sticker PIN (PRST).
#
# K31 gate step: "resident forgot password -> reset with PIN -> logs in with the new password".
# The PIN-only reset was switched off in greenautarky-site 2.12.13 (Odoo #1895, F3a) and is on
# again from 2.17.3 (owner decision 2026-12-16; F3a is accepted risk until Odoo #1915). Expected
# RED on images with greenautarky-site < 2.17.3: the reset answers 403 password_reset_disabled.
#
# DESTRUCTIVE (GA_TEST_DESTRUCTIVE=1, canary only). It creates ONE disposable resident (a
# non-admin user named "PRST <hex>"), resets THAT user's password and deletes it again. No real
# account is touched. It never sends a wrong PIN (that would arm the device's real backoff). It
# mints one console-login token (one refresh token left behind). The PIN, the passwords and the
# token are never printed and never appear on a command line: they travel on stdin only.
#
#   PRST-01  greenautarky_site >= 2.17.3 is installed
#   PRST-02  the disposable resident was created
#   PRST-03  POST /password_reset/users with the real PIN answers 200 and lists the resident
#   PRST-04  POST /password_reset answers 200
#   PRST-05  the NEW password logs in, the OLD one no longer does
#   PRST-06  the residents were told: a persistent notification "Your password was reset on ..."
#   PRST-07  the Core log has the GA-AUDIT line for this reset (outcome ok, this user id) and
#            neither PIN nor either password anywhere in the Core log since the run began
#   PRST-08  the disposable resident is deleted again
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/../lib/test_helpers.sh"

suite_start "PIN password reset: forgot password -> reset with PIN -> new password logs in (PRST)"

CC_DIR="${GA_PRST_CC_DIR:-/mnt/data/supervisor/homeassistant/custom_components}"
SECRETS="${GA_PRST_SECRETS_DIR:-/mnt/data/supervisor/homeassistant/.storage/greenautarky_secrets}"
PIN_FILE="${GA_PRST_PIN_FILE:-$SECRETS/onboarding_pin}"
SECRET_FILE="${GA_PRST_SECRET_FILE:-$SECRETS/console_login_secret}"
CORE="${GA_PRST_CORE:-homeassistant}"
MIN_SITE="2.17.3"
IDS="PRST-01 PRST-02 PRST-03 PRST-04 PRST-05 PRST-06 PRST-07 PRST-08"

if ! ga_destructive "PRST" "PIN password reset on a disposable resident"; then
  for i in $IDS; do skip_test "$i" "part of PRST" "destructive - runs only with GA_TEST_DESTRUCTIVE=1"; done
  suite_end; exit 0
fi
if [ -n "${GA_PRST_BASE:-}" ]; then HA_BASE="$GA_PRST_BASE"; else require_ha_port "PRST-00" || { suite_end; exit 1; }; fi

abort() {   # abort <first id> <why>: every remaining check is a FAIL, never a skip
  _go=0
  for i in $IDS; do [ "$i" = "$1" ] && _go=1; [ "$_go" = 1 ] && show_verdict "$i" "part of PRST" 1 "$2"; done
  suite_end; exit 1
}

SITE_V=$(jq -r '.version // empty' "$CC_DIR/greenautarky_site/manifest.json" 2>/dev/null)
if ga_ver_ge "${SITE_V:-0}" "$MIN_SITE"; then _rc=0; else _rc=1; fi
show_verdict "PRST-01" "greenautarky_site >= $MIN_SITE installed (PIN reset on again)" "$_rc" "installed: ${SITE_V:-unknown}"

PIN=$(tr -d '[:space:]-' < "$PIN_FILE" 2>/dev/null)
[ -n "$PIN" ] || abort PRST-02 "no sticker PIN readable at $PIN_FILE - nothing was changed"

b64url() { base64 -w0 2>/dev/null | tr '+/' '-_' | tr -d '='; }
TOKEN=""
if [ -r "$SECRET_FILE" ]; then
  PJ="{\"exp\":$(( $(date +%s) + 60 )),\"nonce\":\"prst-$(head -c 8 /dev/urandom | od -An -tx1 | tr -d ' \n')\"}"
  SN=$(tr '_-' '/+' < "$SECRET_FILE" | tr -d '\n')
  case $(( (4 - ${#SN} % 4) % 4 )) in 1) PAD="=" ;; 2) PAD="==" ;; 3) PAD="===" ;; *) PAD="" ;; esac
  SH=$(printf '%s%s' "$SN" "$PAD" | base64 -d 2>/dev/null | od -An -tx1 | tr -d ' \n')
  SG=$(printf '%s' "$PJ" | openssl dgst -sha256 -mac HMAC -macopt "hexkey:$SH" -binary 2>/dev/null | b64url)
  TOKEN=$(curl -s --max-time 20 "$HA_BASE/api/ga_remote_login?t=$(printf '%s' "$PJ" | b64url)&s=$SG" 2>/dev/null \
    | sed -n "s/.*access_token[\"']:[ ]*[\"']\\([^\"']*\\).*/\\1/p" | head -1)
fi
[ -n "$TOKEN" ] || abort PRST-02 "no console-login token (secret readable: $([ -r "$SECRET_FILE" ] && echo yes || echo no)) - nothing was changed"

# One websocket command inside the Core container (it has aiohttp). Token and command on stdin.
WS_PY='import asyncio,json,sys,aiohttp
tok,port,cmd=sys.stdin.read().split("\n",2)
async def go():
  async with aiohttp.ClientSession() as s:
    async with s.ws_connect("http://127.0.0.1:%s/api/websocket"%port) as w:
      await w.receive_json(); await w.send_json({"type":"auth","access_token":tok})
      if (await w.receive_json()).get("type")!="auth_ok": print("{\"auth\":false}"); return
      await w.send_json({"id":1,**json.loads(cmd)}); r=await w.receive_json()
      print(json.dumps(r.get("result") if r.get("success") else {"error":r.get("error")}))
asyncio.run(go())'
ws() { printf '%s\n%s\n%s' "$TOKEN" "${HA_BASE##*:}" "$1" | docker exec -i "$CORE" python3 -c "$WS_PY" 2>/dev/null; }
post() {   # post <path> <json body on stdin> -> "<body>\n<http code>"
  curl -s --max-time 30 -X POST -H 'Content-Type: application/json' -d @- -w '\n%{http_code}' "$HA_BASE$1"
}
login() {   # login <user> <password> -> 0 when the login flow returns an auth code
  _f=$(curl -s --max-time 20 -X POST -H 'Content-Type: application/json' \
    -d "{\"client_id\":\"$HA_BASE/\",\"handler\":[\"homeassistant\",null],\"redirect_uri\":\"$HA_BASE/?auth_callback=1\"}" \
    "$HA_BASE/auth/login_flow" | jq -r '.flow_id // empty' 2>/dev/null)
  [ -n "$_f" ] || return 1
  _c=$(printf '{"client_id":"%s/","username":"%s","password":"%s"}' "$HA_BASE" "$1" "$2" \
    | curl -s --max-time 20 -X POST -H 'Content-Type: application/json' -d @- "$HA_BASE/auth/login_flow/$_f" \
    | jq -r '.result // empty' 2>/dev/null)
  [ -n "$_c" ]
}

SUFFIX=$(head -c 4 /dev/urandom | od -An -tx1 | tr -d ' \n')
RNAME="PRST $SUFFIX"; RUSER="prst-$SUFFIX"
OLDPW="old-$(head -c 12 /dev/urandom | od -An -tx1 | tr -d ' \n')"
NEWPW="new-$(head -c 12 /dev/urandom | od -An -tx1 | tr -d ' \n')"
START=$(date -u +%Y-%m-%dT%H:%M:%S)

CR=$(ws "{\"type\":\"config/auth/create\",\"name\":\"$RNAME\",\"group_ids\":[\"system-users\"]}")
RUID=$(printf '%s' "$CR" | jq -r '.user.id // empty' 2>/dev/null)
if [ -n "$RUID" ]; then
  PR=$(ws "{\"type\":\"config/auth_provider/homeassistant/create\",\"user_id\":\"$RUID\",\"username\":\"$RUSER\",\"password\":\"$OLDPW\"}")
  login "$RUSER" "$OLDPW" && _rc=0 || _rc=1
else _rc=1; fi
show_verdict "PRST-02" "a disposable resident exists and logs in with its OLD password" "$_rc" "user id: ${RUID:-none}; create: $(printf '%s' "${CR:-}" | head -c 100)"
if [ "$_rc" != 0 ]; then
  [ -n "$RUID" ] && ws "{\"type\":\"config/auth/delete\",\"user_id\":\"$RUID\"}" >/dev/null
  abort PRST-03 "no disposable resident - nothing else was changed"
fi

# PRST-03/04: the two calls the reset page makes, with the REAL PIN (never a wrong one)
R=$(printf '{"pin":"%s"}' "$PIN" | post /api/greenautarky_site/password_reset/users)
C=$(printf '%s\n' "$R" | tail -n 1); B=$(printf '%s\n' "$R" | sed '$d')
if [ "$C" = 200 ] && printf '%s' "$B" | jq -e --arg u "$RUSER" '.users | map(.username) | index($u) != null' >/dev/null 2>&1; then _rc=0; else _rc=1; fi
show_verdict "PRST-03" "the real PIN lists the resident (200, not 403 password_reset_disabled)" "$_rc" "HTTP $C $(printf '%s' "$B" | jq -r '.code // .status // empty' 2>/dev/null)"

R=$(printf '{"pin":"%s","username":"%s","new_password":"%s"}' "$PIN" "$RUSER" "$NEWPW" | post /api/greenautarky_site/password_reset)
C=$(printf '%s\n' "$R" | tail -n 1); B=$(printf '%s\n' "$R" | sed '$d')
if [ "$C" = 200 ] && [ "$(printf '%s' "$B" | jq -r '.status // empty' 2>/dev/null)" = ok ]; then _rc=0; else _rc=1; fi
show_verdict "PRST-04" "the reset answers 200 status ok" "$_rc" "HTTP $C $(printf '%s' "$B" | jq -r '.code // .error // .status // empty' 2>/dev/null)"

if login "$RUSER" "$NEWPW" && ! login "$RUSER" "$OLDPW"; then _rc=0; else _rc=1; fi
show_verdict "PRST-05" "the NEW password logs in, the OLD one does not" "$_rc" "new: $(login "$RUSER" "$NEWPW" && echo ok || echo refused); old: $(login "$RUSER" "$OLDPW" && echo ok || echo refused)"

N=$(ws '{"type":"persistent_notification/get"}')
if printf '%s' "$N" | jq -e '[.. | .message? // empty | strings] | any(test("^Your password was reset on .*If this was not you, contact support\\.$"))' >/dev/null 2>&1; then _rc=0; else _rc=1; fi
show_verdict "PRST-06" "a persistent notification tells the residents (\"Your password was reset on ...\")" "$_rc" "notifications: $(printf '%s' "$N" | jq -r '[.. | .notification_id? // empty] | length' 2>/dev/null)"

LOG=$(docker logs --since "$START" "$CORE" 2>&1 | grep -i "greenautarky_site\|GA-AUDIT")
if printf '%s' "$LOG" | grep -q "GA-AUDIT password_reset action=reset outcome=ok user_id=$RUID " \
   && ! printf '%s' "$LOG" | grep -qF -e "$PIN" -e "$OLDPW" -e "$NEWPW"; then _rc=0; else _rc=1; fi
show_verdict "PRST-07" "Core log: GA-AUDIT line for this reset, no PIN or password in the log" "$_rc" \
  "audit line: $(printf '%s' "$LOG" | grep -c "GA-AUDIT password_reset action=reset outcome=ok user_id=$RUID "); secrets in log: $(printf '%s' "$LOG" | grep -cF -e "$PIN" -e "$OLDPW" -e "$NEWPW")"

ws "{\"type\":\"config/auth/delete\",\"user_id\":\"$RUID\"}" >/dev/null
if login "$RUSER" "$NEWPW"; then _rc=1; else _rc=0; fi
show_verdict "PRST-08" "the disposable resident is deleted again (its login no longer works)" "$_rc" "user id: $RUID"

suite_end
