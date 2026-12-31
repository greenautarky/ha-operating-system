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
#   PRST-06  the residents were told: a NEW persistent notification (not one left by an earlier
#            run) "Your password was reset on ..."; it is dismissed again afterwards
#   PRST-07  the Core log has the GA-AUDIT line for this reset (outcome ok, this user id) and
#            neither PIN (non-hex boundaries) nor either password nor the username on ANY line of the Core log since the run began
#   PRST-08  the disposable resident is gone (checked in the user list, not inferred from a login)
#
# Secrets: the PIN, both passwords and the token travel on stdin or in the environment of the
# one process that needs them, never in argv. Same exception as the sibling suites (RIN-10,
# TEL-54): the console-login request carries the signed token in its URL (valid 60 s) and
# openssl gets the HMAC key as -macopt - the mechanism e2e_user_flows CON-02 uses. A trap (EXIT, INT, TERM, HUP)
# removes the disposable resident when the run is interrupted.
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

abort() {   # abort <first id> <why>: every remaining check is a FAIL, never a skip
  _go=0
  for i in $IDS; do [ "$i" = "$1" ] && _go=1; [ "$_go" = 1 ] && show_verdict "$i" "part of PRST" 1 "$2"; done
  suite_end; exit 1
}

if [ -n "${GA_PRST_BASE:-}" ]; then HA_BASE="$GA_PRST_BASE"; else require_ha_port "PRST-00" || abort PRST-01 "Home Assistant port unresolved - nothing was changed"; fi

SITE_V=$(jq -r '.version // empty' "$CC_DIR/greenautarky_site/manifest.json" 2>/dev/null)
if ga_ver_ge "${SITE_V:-0}" "$MIN_SITE"; then _rc=0; else _rc=1; fi
show_verdict "PRST-01" "greenautarky_site >= $MIN_SITE installed (PIN reset on again)" "$_rc" "installed: ${SITE_V:-unknown}"

PIN=$(tr -d '[:space:]-' < "$PIN_FILE" 2>/dev/null)
printf '%s' "$PIN" | grep -qE '^[0-9]{6}$' || abort PRST-02 "no 6-digit sticker PIN readable at $PIN_FILE - nothing was changed (a malformed PIN would arm the real backoff)"

b64url() { base64 -w0 2>/dev/null | tr '+/' '-_' | tr -d '='; }
TOKEN=""
if [ -r "$SECRET_FILE" ]; then
  PJ="{\"exp\":$(( $(date +%s) + 60 )),\"nonce\":\"prst-$(head -c 8 /dev/urandom | od -An -tx1 | tr -d ' \n')\"}"
  # Same order as the server (console_login._read_console_secret): hex first, then base64url.
  RAW=$(tr -d '[:space:]' < "$SECRET_FILE")
  if [ "${#RAW}" -ge 64 ] && [ $(( ${#RAW} % 2 )) -eq 0 ] && printf '%s' "$RAW" | grep -qE '^[0-9a-fA-F]+$'; then
    SH="$RAW"
  else
    SN=$(printf '%s' "$RAW" | tr '_-' '/+')
    case $(( (4 - ${#SN} % 4) % 4 )) in 1) PAD="=" ;; 2) PAD="==" ;; 3) PAD="===" ;; *) PAD="" ;; esac
    SH=$(printf '%s%s' "$SN" "$PAD" | base64 -d 2>/dev/null | od -An -tx1 | tr -d ' \n')
  fi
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
START="$(date -u +%Y-%m-%dT%H:%M:%S)Z"
RUID=""; NEW_NOTES=""
CLEANED=0
cleanup() {   # on EXIT/INT/TERM/HUP, once: never leave the disposable resident or its notice behind
  [ "$CLEANED" = 1 ] && return
  [ -n "$RUID" ] && ws "{\"type\":\"config/auth/delete\",\"user_id\":\"$RUID\"}" >/dev/null 2>&1
  for _n in $NEW_NOTES; do
    printf 'header = "Authorization: Bearer %s"\n' "$TOKEN" | curl -s --max-time 20 --config - -X POST \
      -H 'Content-Type: application/json' -d "{\"notification_id\":\"$_n\"}" \
      "$HA_BASE/api/services/persistent_notification/dismiss" >/dev/null 2>&1
  done
  NEW_NOTES=""; CLEANED=1
}
trap cleanup EXIT
trap 'exit 1' INT TERM HUP
note_ids() { ws '{"type":"persistent_notification/get"}' | jq -r 'if type=="array" then .[].notification_id elif type=="object" then (.[] | .notification_id? // empty) else empty end' 2>/dev/null | sort; }
NOTES_BEFORE=$(note_ids)

CR=$(ws "{\"type\":\"config/auth/create\",\"name\":\"$RNAME\",\"group_ids\":[\"system-users\"]}")
RUID=$(printf '%s' "$CR" | jq -r '.user.id // empty' 2>/dev/null)
if [ -n "$RUID" ]; then
  ws "{\"type\":\"config/auth_provider/homeassistant/create\",\"user_id\":\"$RUID\",\"username\":\"$RUSER\",\"password\":\"$OLDPW\"}" >/dev/null
  login "$RUSER" "$OLDPW" && _rc=0 || _rc=1
else _rc=1; fi
show_verdict "PRST-02" "a disposable resident exists and logs in with its OLD password" "$_rc" "user id: ${RUID:-none}; create: $(printf '%s' "${CR:-}" | head -c 100)"
if [ "$_rc" != 0 ]; then
  cleanup
  abort PRST-03 "no disposable resident - nothing else was changed"
fi

# PRST-03/04: the two calls the reset page makes, with the REAL PIN (never a wrong one)
R=$(printf '{"pin":"%s"}' "$PIN" | post /api/greenautarky_site/password_reset/users)
C=$(printf '%s\n' "$R" | tail -n 1); B=$(printf '%s\n' "$R" | sed '$d')
if [ "$C" = 200 ] && printf '%s' "$B" | jq -e --arg u "$RUSER" '.users | map(.username) | index($u) != null' >/dev/null 2>&1; then _rc=0; else _rc=1; fi
C3="$C"
show_verdict "PRST-03" "the real PIN lists the resident (200, not 403 password_reset_disabled)" "$_rc" "HTTP $C $(printf '%s' "$B" | jq -r '.code // .status // empty' 2>/dev/null)"

if [ "$_rc" != 0 ]; then
  # PRST-03 was refused: do not send the PIN again (a 401 would count toward the real backoff)
  C="-"; B="{}"; _rc=1
  show_verdict "PRST-04" "the reset answers 200 status ok" 1 "not sent: PRST-03 failed (HTTP $C3)"
else
R=$(printf '{"pin":"%s","username":"%s","new_password":"%s"}' "$PIN" "$RUSER" "$NEWPW" | post /api/greenautarky_site/password_reset)
C=$(printf '%s\n' "$R" | tail -n 1); B=$(printf '%s\n' "$R" | sed '$d')
if [ "$C" = 200 ] && [ "$(printf '%s' "$B" | jq -r '.status // empty' 2>/dev/null)" = ok ]; then _rc=0; else _rc=1; fi
show_verdict "PRST-04" "the reset answers 200 status ok" "$_rc" "HTTP $C $(printf '%s' "$B" | jq -r '.code // .error // .status // empty' 2>/dev/null)"
fi

login "$RUSER" "$NEWPW" && NEW_OK=ok || NEW_OK=refused
login "$RUSER" "$OLDPW" && OLD_OK=ok || OLD_OK=refused
if [ "$NEW_OK" = ok ] && [ "$OLD_OK" = refused ]; then _rc=0; else _rc=1; fi
show_verdict "PRST-05" "the NEW password logs in, the OLD one does not" "$_rc" "new: $NEW_OK; old: $OLD_OK"

NEW_NOTES=""
for _id in $(note_ids); do printf '%s\n' "$NOTES_BEFORE" | grep -qxF "$_id" || NEW_NOTES="$NEW_NOTES $_id"; done
N=$(ws '{"type":"persistent_notification/get"}')
if printf '%s' "$N" | jq -e --arg ids "$NEW_NOTES" '[ .[] | select(.notification_id as $i | ($ids | split(" ") | index($i)) != null) | .message ] | any(startswith("Your password was reset on ") and endswith("If this was not you, contact support."))' >/dev/null 2>&1; then _rc=0; else _rc=1; fi
show_verdict "PRST-06" "a NEW persistent notification tells the residents (\"Your password was reset on ...\")" "$_rc" "new notifications: $(printf '%s' "$NEW_NOTES" | wc -w | tr -d ' ')"

# the whole Core log since the run began: the audit line is looked for, secrets are looked for on EVERY line
LOG=$(docker logs --since "$START" "$CORE" 2>&1)
AUDIT_N=$(printf '%s\n' "$LOG" | grep -c "GA-AUDIT password_reset action=reset outcome=ok user_id=$RUID ")
# The PIN (6 digits) is matched only with non-hex boundaries: it must not false-red on a hex id
# that happens to contain those digits. The passwords carry 24 random hex digits, the username
# 8: plain substring. The typed username must not be in the log either (PII-ish, attacker text).
LEAK_N=$(printf '%s\n' "$LOG" | P="$PIN" O="$OLDPW" W="$NEWPW" U="$RUSER" awk '
  BEGIN { re = "(^|[^0-9a-fA-F])" ENVIRON["P"] "([^0-9a-fA-F]|$)" }
  $0 ~ re || index($0,ENVIRON["O"]) || index($0,ENVIRON["W"]) || index($0,ENVIRON["U"]) { n++ }
  END { print n+0 }')
if [ "$AUDIT_N" -ge 1 ] && [ "$LEAK_N" -eq 0 ]; then _rc=0; else _rc=1; fi
show_verdict "PRST-07" "Core log: GA-AUDIT line for this reset, no PIN, password or username on any line" "$_rc" "audit lines: $AUDIT_N; lines with a secret: $LEAK_N"

cleanup_resident_only() { ws "{\"type\":\"config/auth/delete\",\"user_id\":\"$RUID\"}" >/dev/null 2>&1; }
cleanup_resident_only
LST=$(ws '{"type":"config/auth/list"}')
if printf '%s' "$LST" | jq -e --arg id "$RUID" 'type=="array" and (map(.id) | index($id) == null)' >/dev/null 2>&1; then _rc=0; else _rc=1; fi
show_verdict "PRST-08" "the disposable resident is gone from the user list" "$_rc" "user id: $RUID"
RUID=""; cleanup   # dismisses the notification(s) this run created

suite_end
