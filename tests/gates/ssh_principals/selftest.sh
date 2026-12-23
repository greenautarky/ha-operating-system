#!/usr/bin/env bash
# =============================================================================
# selftest.sh — the certificate principal: anchor and label (ADR-0019 amd. C)
# =============================================================================
# The principal is what stops a certificate issued for one device from opening
# another. Two ways to get that wrong, neither visible in a normal run:
#
#   * accept a name that is not per-device — every device ships as "kibu", so a
#     certificate naming it would open every not-yet-onboarded device at once;
#   * let one writer clobber the other — if the fleet-manager's label write
#     dropped the device's own anchor, a rename or an outage would lock
#     everybody out of a device that was working a second earlier;
#   * take the label from anything but ga_manager's own data dir as a plain,
#     small, regular file — or accept a label naming a different device.
#
# So this runs the LIVE scripts against fixture trees in both directions.
# Offline, no device, no build.
# -----------------------------------------------------------------------------
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"
LIB="$ROOT/buildroot-external/rootfs-overlay/usr/libexec"
PRINCIPALS="$LIB/ga-ssh-principals"
PREPARE="$LIB/ga-sshd-prepare"
LABELER="$LIB/ga-ssh-principal-label"
# the labeler sources the data-root resolver (Odoo #1610); on a device it is /usr/libexec
export GA_DATA_ROOT_LIB="$LIB/ga-data-root.sh"

RED=$'\033[0;31m'; GRN=$'\033[0;32m'; NC=$'\033[0m'
fails=0; ran=0
bad() { printf '  %sFAIL%s  %s\n' "$RED" "$NC" "$*"; fails=$((fails + 1)); }
ok()  { printf '  %sok%s    %s\n' "$GRN" "$NC" "$*"; }
[[ -x "$PRINCIPALS" ]] || { echo "FATAL: $PRINCIPALS missing"; exit 1; }
[[ -x "$PREPARE"    ]] || { echo "FATAL: $PREPARE missing"; exit 1; }
[[ -x "$LABELER"    ]] || { echo "FATAL: $LABELER missing"; exit 1; }

WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
fresh() { local d="$WORK/$1"; rm -rf "$d"; mkdir -p "$d"; printf '%s' "$d"; }
P() { GA_SSH_PRINCIPALS_DIR="$1" /bin/sh "$PRINCIPALS" "${@:2}" 2>/dev/null; }
lines() { tr '\n' ' ' < "$1/root" 2>/dev/null; }
# NOT `[[ ... ]] && ok || bad` — that runs bad() whenever ok() fails, which
# is how a suite starts reporting failures it did not have (SC2015).
eq() {  # <dir> <expected> <description>
  local got; got="$(lines "$1")"; ran=$((ran + 1))
  if [[ "$got" == "$2" ]]; then ok "$3 → $got"; else bad "$3 → got '$got', want '$2'"; fi
}

refuse() {  # <dir> <role> <identity> <description>
  ran=$((ran + 1))
  if P "$1" "$2" "$3"; then bad "accepted $2 '$3' — $4"; else ok "refused $2 '$3' — $4"; fi
}

echo "── names the device must refuse ──"
d="$(fresh refuse)"
refuse "$d" label  "kibu"              "the name EVERY device ships with"
refuse "$d" label  "*"                 "wildcard"
refuse "$d" label  "KIB-DUS-1234567"   "DSGW label, 7 digits"
refuse "$d" label  "KIB-XYZ-00000000"  "unknown device-class prefix"
refuse "$d" label  "KIB-SON-*"         "wildcard in the id"
refuse "$d" label  "KIB-DUS-*"         "wildcard in the id"
refuse "$d" label  "KIB-SON-31"        "short form — not the 8-digit fleet id"
refuse "$d" label  "KIB-SON-00000901 KIB-SON-00000902" "two ids in one value"
refuse "$d" label  $'KIB-SON-00000901\nKIB-SON-00000902' "newline injection"
refuse "$d" label  ""                  "empty label"
refuse "$d" anchor ""                  "empty anchor"
refuse "$d" anchor "serial with space" "anchor outside the charset"
refuse "$d" bogus  "x"                 "unknown role"
ran=$((ran + 1))
if [[ -e "$d/root" ]]; then bad "a refused write still created a principals file"
else ok "no principals file created by any refused write"; fi

echo "── the two writers must not clobber each other ──"
d="$(fresh both)"
P "$d" anchor "ABCDEF0123456789" >/dev/null
eq "$d" "ABCDEF0123456789 " "anchor alone"
P "$d" label "KIB-DUS-12345678" >/dev/null
eq "$d" "ABCDEF0123456789 KIB-DUS-12345678 " "DSGW-210 label KIB-DUS-<8 digits> accepted"
P "$d" label "KIB-SON-00000901" >/dev/null
eq "$d" "ABCDEF0123456789 KIB-SON-00000901 " "label added, anchor kept"

# The case that matters on a rename: the fleet-manager rewrites the label and
# the device's own anchor has to survive it, or a rename is a lockout.
P "$d" label "KIB-SON-00000909" >/dev/null
eq "$d" "ABCDEF0123456789 KIB-SON-00000909 " "label REWRITTEN, anchor survives"

P "$d" anchor "FEDCBA9876543210" >/dev/null
eq "$d" "FEDCBA9876543210 KIB-SON-00000909 " "anchor rewritten, label survives"

d="$(fresh dedup)"
P "$d" anchor "KIB-SON-00000901" >/dev/null; P "$d" label "KIB-SON-00000901" >/dev/null
eq "$d" "KIB-SON-00000901 " "identical anchor and label are deduplicated"

echo "── the anchor must come from HARDWARE, never from machine-id ──"
# Drives the LIVE ga-sshd-prepare (never a copy of its anchor logic) with the
# device paths moved into the fixture dir.
prep() {  # <dir> <dt-serial|-> <cpuinfo-body|-> [ca|noca]
  local d="$1"
  [[ "$2" != "-" ]] && printf '%s\0' "$2" > "$d/dt-serial"
  [[ "$3" != "-" ]] && printf '%s\n' "$3" > "$d/cpuinfo"
  [[ "${4:-ca}" == "ca" ]] && printf 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFixtureFixtureFixtureFixtureFixtureFixture01 test-ca\n' > "$d/ca.pub"
  GA_SSHD_KEYDIR="$d/keys" GA_SSH_CA_PUB="$d/ca.pub" GA_SSH_PRINCIPALS_DIR="$d" \
  GA_SSH_PRINCIPALS_BIN="$PRINCIPALS" GA_DT_SERIAL="$d/dt-serial" GA_CPUINFO="$d/cpuinfo" \
  GA_SSHD_PREPARE_VAR_EMPTY=0 /bin/sh "$PREPARE" 2>/dev/null
}
d="$(fresh dt)";   prep "$d" "RV1109SERIAL0001" "-"
eq "$d" "RV1109SERIAL0001 " "devicetree serial → anchored"
d="$(fresh cpu)";  prep "$d" "-" $'processor\t: 0\nSerial\t\t: CPUSERIAL00042'
eq "$d" "CPUSERIAL00042 " "cpuinfo Serial → anchored"
d="$(fresh none)"; prep "$d" "-" "-";                                      ran=$((ran + 1))
if [[ -e "$d/root" ]]; then bad "no hardware serial but a principal was written anyway"
else ok "no hardware serial → NO anchor (machine-id refused), break-glass only"; fi

d="$(fresh noca)"; prep "$d" "RV1109SERIAL0001" "-" noca;               ran=$((ran + 1))
if [[ -e "$d/root" ]]; then bad "shared-plane image (no CA baked) but a principal was written"
else ok "no CA baked (below BOSv1.4.0) → prepare leaves the principals alone"; fi

echo "── the label from ga_manager (its own data dir, pinned slug) ──"
# lab <dir> <source-content|-> [ca|noca] [own-label|-] [identity-device_id|-|@raw]
# Every path is inside <dir>; stderr goes to <dir>/err so the no-echo cases
# can read what would have reached the journal. The 5th argument writes
# ga_manager's private ga-identity.json the way identity_write.py does
# (json.dumps indent=2, sort_keys) — or, prefixed with @, raw content.
idjson() { printf '{\n  "device_id": "%s",\n  "device_type": "ihost",\n  "schema_version": 1,\n  "url_prefix": "abc123"\n}\n' "$1"; }
lab() {
  local d="$1"
  [[ "$2" != "-" ]] && printf '%s' "$2" > "$d/src"
  [[ "${3:-ca}" == "ca" ]] && printf 'ssh-ed25519 AAAA test-ca\n' > "$d/ca.pub"
  [[ "${4:--}" != "-" ]] && printf '%s\n' "$4" > "$d/own-label"
  case "${5:--}" in -) ;; @*) printf '%s' "${5#@}" > "$d/identity.json" ;; *) idjson "$5" > "$d/identity.json" ;; esac
  GA_SSH_CA_PUB="$d/ca.pub" GA_SSH_LABEL_BRIDGE="$d/src" GA_DEVICE_LABEL_FILE="$d/own-label" \
  GA_IDENTITY_FILE="$d/identity.json" \
  GA_SSH_PRINCIPALS_DIR="$d" GA_SSH_PRINCIPALS_BIN="$PRINCIPALS" \
  /bin/sh "$LABELER" 2>"$d/err"
}
anchored() { local d; d="$(fresh "$1")"; P "$d" anchor "RV1109SERIAL0001" >/dev/null; printf '%s' "$d"; }
d="$(anchored lab-ok)"; lab "$d" $'KIB-SON-00000901\n' ca - "KIB-SON-00000901"
eq "$d" "RV1109SERIAL0001 KIB-SON-00000901 " "label applied, anchor kept (own identity from ga-identity.json)"
d="$(anchored lab-two)"; lab "$d" $'KIB-SON-00000901\nkibu\n' ca - "KIB-SON-00000901"
eq "$d" "RV1109SERIAL0001 " "two-line value refused whole (no first-line trimming)"
d="$(anchored lab-bad)"; lab "$d" $'kibu\n' ca - "KIB-SON-00000901"
eq "$d" "RV1109SERIAL0001 " "label 'kibu' refused"
d="$(fresh lab-noca)"; lab "$d" $'KIB-SON-00000901\n' noca;                ran=$((ran + 1))
if [[ -e "$d/root" ]]; then bad "no CA baked but the label was applied"
else ok "no CA baked (below BOSv1.4.0) → label ignored"; fi

echo "── (ii) the label must be THIS device's when the device knows its own ──"
d="$(anchored own-match)"; lab "$d" $'KIB-SON-00000901\n' ca "KIB-SON-00000901"
eq "$d" "RV1109SERIAL0001 KIB-SON-00000901 " "label equals /mnt/data/ga-device-label → applied"
d="$(anchored own-foreign)"; lab "$d" $'KIB-SON-00000955\n' ca "KIB-SON-00000901"
eq "$d" "RV1109SERIAL0001 " "FOREIGN label (another device's) refused"
d="$(anchored own-garbage)"; lab "$d" $'KIB-SON-00000901\n' ca "not-a-label"
eq "$d" "RV1109SERIAL0001 " "own-label file unusable → refused (fail closed)"
d="$(anchored own-rename)"; lab "$d" $'KIB-SON-00000901\n' ca "KIB-SON-00000901"
lab "$d" $'KIB-SON-00000955\n' ca "KIB-SON-00000901"
eq "$d" "RV1109SERIAL0001 KIB-SON-00000901 " "a later foreign label does not replace the device's own"

echo "── (ii-b) no own identity at all → refuse, never accept on shape alone ──"
# Measured 2026-10-06 on a fresh-flashed BOSv1.4.0-rc4 canary: no
# /mnt/data/ga-device-label (its flasher stage is retired, the add-on cannot
# write /mnt/data), so the label was "accepted on shape alone". ga_manager's
# private ga-identity.json (written by identity-write / the fm backfill) WAS
# there and is now the second source of the device's own label.
d="$(anchored noid)"; lab "$d" $'KIB-SON-00000901\n'
eq "$d" "RV1109SERIAL0001 " "no own-label file AND no ga-identity.json → refused, anchor kept"
ran=$((ran + 1))
if grep -q "no own identity" "$d/err" && grep -q "ga-identity.json" "$d/err"; then ok "the refusal says why and names both sources"
else bad "refused without saying why (or without naming the sources): $(cat "$d/err")"; fi
ran=$((ran + 1))
if grep -q "accepting" "$d/err"; then bad "the journal still claims a shape-only accept: $(cat "$d/err")"
else ok "no shape-only accept message"; fi
d="$(anchored id-foreign)"; lab "$d" $'KIB-SON-00000955\n' ca - "KIB-SON-00000901"
eq "$d" "RV1109SERIAL0001 " "label differs from ga-identity.json device_id → refused"
d="$(anchored id-nodev)"; lab "$d" $'KIB-SON-00000901\n' ca - '@{"url_prefix": "abc123"}'
eq "$d" "RV1109SERIAL0001 " "ga-identity.json without device_id → refused (fail closed)"
d="$(anchored id-kibu)"; lab "$d" $'KIB-SON-00000901\n' ca - "kibu"
eq "$d" "RV1109SERIAL0001 " "ga-identity.json device_id not a fleet label → refused"
d="$(anchored id-sym)"; idjson "KIB-SON-00000901" > "$d/elsewhere.json"; ln -s "$d/elsewhere.json" "$d/identity.json"
lab "$d" $'KIB-SON-00000901\n'
eq "$d" "RV1109SERIAL0001 " "ga-identity.json is a symlink → refused (regular file required)"
d="$(anchored both-agree)"; lab "$d" $'KIB-SON-00000901\n' ca "KIB-SON-00000901" "KIB-SON-00000901"
eq "$d" "RV1109SERIAL0001 KIB-SON-00000901 " "both own sources present and equal → applied"
d="$(anchored both-differ)"; lab "$d" $'KIB-SON-00000901\n' ca "KIB-SON-00000901" "KIB-SON-00000955"
eq "$d" "RV1109SERIAL0001 " "own sources DISAGREE → refused even though one matches"
# The window on a fresh device: the label may arrive before the identity. The
# first run refuses; when ga-identity.json appears the .path unit runs the
# script again (PathChanged on it, checked below) and the label is applied.
d="$(anchored late-id)"; lab "$d" $'KIB-SON-00000901\n'
eq "$d" "RV1109SERIAL0001 " "label before identity → refused for now, anchor kept"
lab "$d" - ca - "KIB-SON-00000901"
eq "$d" "RV1109SERIAL0001 KIB-SON-00000901 " "identity arrives, script re-runs → applied"

echo "── (iii) a symlink is refused, and nothing from its target is echoed ──"
ONELINE="deadbeefcafef00d1234567890abcdef"
d="$(anchored sym-other)"; printf '%s\n' "$ONELINE" > "$d/other"; ln -s "$d/other" "$d/src"; lab "$d" -
eq "$d" "RV1109SERIAL0001 " "symlink to a one-line file → principals unchanged"
ran=$((ran + 1))
if grep -q "$ONELINE" "$d/err"; then bad "the symlink target's content reached stderr (journal): $(cat "$d/err")"
else ok "symlink target's content not echoed"; fi
d="$(anchored sym-valid)"; printf 'KIB-SON-00000901\n' > "$d/elsewhere"; ln -s "$d/elsewhere" "$d/src"; lab "$d" -
eq "$d" "RV1109SERIAL0001 " "symlink even to a VALID label → refused (regular file required)"
d="$(anchored echo-direct)"; ran=$((ran + 1))
# Captured first: under pipefail, `writer | grep -q` takes the writer's
# non-zero exit and would report "not echoed" whatever grep found.
out="$(GA_SSH_PRINCIPALS_DIR="$d" /bin/sh "$PRINCIPALS" label "$ONELINE" 2>&1)"
if [[ "$out" == *"$ONELINE"* ]]; then
  bad "ga-ssh-principals echoes a refused value"
else ok "ga-ssh-principals does not echo a refused value"; fi
d="$(anchored echo-shaped)"; lab "$d" $'not-a-label-0042\n';             ran=$((ran + 1))
if grep -q "not-a-label-0042" "$d/err"; then bad "a refused regular-file value was echoed: $(cat "$d/err")"
else ok "a refused regular-file value is not echoed"; fi

echo "── (iv) a source that never ends must not hang the unit ──"
prompt() {  # <dir> <description> — runs lab under a 5 s bound
  local d="$1" rc=0; ran=$((ran + 1))
  timeout 5 bash -c "$(declare -f lab); PRINCIPALS='$PRINCIPALS' LABELER='$LABELER' lab '$d' -" || rc=$?
  if (( rc == 124 )); then bad "$2 — did not finish within 5 s"
  elif (( rc == 0 )); then bad "$2 — accepted (rc 0)"
  else ok "$2 — refused promptly (rc $rc)"; fi
}
d="$(anchored dev-zero)"; ln -s /dev/zero "$d/src"; prompt "$d" "symlink to /dev/zero"
d="$(anchored fifo)"; mkfifo "$d/src"; prompt "$d" "a FIFO with no writer"
d="$(anchored huge)"; truncate -s 1G "$d/src"; prompt "$d" "a 1 GiB sparse regular file"
eq "$d" "RV1109SERIAL0001 " "the 1 GiB file changed nothing"

echo "── (i) the default paths: ga_manager's /data under the pinned slug, never /share ──"
UNITS="$ROOT/buildroot-external/rootfs-overlay/usr/lib/systemd/system"
PRIME="$ROOT/buildroot-external/rootfs-overlay/etc/ga-addon-prime.conf"
SLUG="$(grep -vE '^[[:space:]]*(#|$)' "$PRIME" | grep '_ga_manager$' | head -1)"
WANT="/mnt/data/supervisor/addons/data/$SLUG/ga-ssh-principal-label"
WANT_ID="/mnt/data/supervisor/addons/data/$SLUG/ga-identity.json"
# Supervisor 2026.10+ renamed addons/ to apps/; a .path unit cannot call the resolver, so it names both.
WANT_A="/mnt/data/supervisor/apps/data/$SLUG/ga-ssh-principal-label"
WANT_ID_A="/mnt/data/supervisor/apps/data/$SLUG/ga-identity.json"
PATH_UNIT="$(sed -n 's/^PathChanged=//p' "$UNITS/ga-ssh-principal-label.path")"
# shellcheck disable=SC2016  # the literal default text in the script
SCRIPT_DEF="$(sed -n 's/^SRC="\${GA_SSH_LABEL_BRIDGE:-\$R\(.*\)}"$/\1/p' "$LABELER")"
ran=$((ran + 1))
if [[ "$SLUG" == "99f1cad4_ga_manager" ]]; then ok "pinned slug from ga-addon-prime.conf: $SLUG"
else bad "pinned slug from ga-addon-prime.conf is '$SLUG', want 99f1cad4_ga_manager"; fi
ran=$((ran + 1))
if grep -qxF "$WANT" <<<"$PATH_UNIT"; then ok ".path unit watches $WANT"
else bad ".path unit watches '$PATH_UNIT', want '$WANT'"; fi
ran=$((ran + 1))
if grep -qxF "$WANT_ID" <<<"$PATH_UNIT"; then ok ".path unit also watches $WANT_ID (label-before-identity window)"
else bad ".path unit does not watch $WANT_ID — a label refused before the identity existed is never re-applied"; fi
ran=$((ran + 1))
if grep -qxF "$WANT_A" <<<"$PATH_UNIT" && grep -qxF "$WANT_ID_A" <<<"$PATH_UNIT"; then ok ".path unit also watches both files under apps/ (Supervisor 2026.10+)"
else bad ".path unit lacks the apps/ variants '$WANT_A' / '$WANT_ID_A' — dead on Supervisor 2026.10+"; fi
ran=$((ran + 1))
if grep -qE '^SRC="\$\{GA_SSH_LABEL_BRIDGE:-\$GM_DATA_DIR/ga-ssh-principal-label\}"$' "$LABELER" && grep -qE '^ID_FILE="\$\{GA_IDENTITY_FILE:-\$GM_DATA_DIR/ga-identity.json\}"$' "$LABELER"; then ok "script defaults come from the resolved data dir (no literal path)"
else bad "script's default sources no longer come from \$GM_DATA_DIR (script changed shape)"; fi
ran=$((ran + 1))
if grep <<<"$(grep -vE '^\s*#' "$LABELER" "$UNITS/ga-ssh-principal-label.path" "$UNITS/ga-ssh-principal-label.service")" -q 'supervisor/share\|\*_ga_manager'; then
  bad "the label plumbing still names /share or globs *_ga_manager"
else ok "no /share path and no *_ga_manager glob in the label plumbing"; fi
ran=$((ran + 1))
if grep -qE '^TimeoutStartSec=[0-9]' "$UNITS/ga-ssh-principal-label.service"; then ok "the oneshot has a TimeoutStartSec"
else bad "the oneshot has no TimeoutStartSec — a stuck read would hold it for ever"; fi

# Behavioural half, run through the DEFAULTS (GA_ROOT only): a label at the
# old share path changes nothing; the same label at the new path is applied.
# groot <name> [addons|apps]: apps is the BOSv1.6 layout (default), addons the 1.5.x one
groot() { local r; r="$(fresh "$1")"; mkdir -p "$r/etc/ssh" "$r/p" "$r/mnt/data/supervisor/share" "$r/mnt/data/supervisor/${2:-apps}/data/$SLUG"
  printf 'ssh-ed25519 AAAA test-ca\n' > "$r/etc/ssh/ga_user_ca.pub"; P "$r/p" anchor "RV1109SERIAL0001" >/dev/null; printf '%s' "$r"; }
gl() { GA_ROOT="$1" GA_SSH_PRINCIPALS_DIR="$1/p" GA_SSH_PRINCIPALS_BIN="$PRINCIPALS" /bin/sh "$LABELER" 2>/dev/null; }
r="$(groot old-share)"; printf 'KIB-SON-00000901\n' > "$r/mnt/data/supervisor/share/ga-ssh-principal-label"; gl "$r"
eq "$r/p" "RV1109SERIAL0001 " "a label at the OLD /share path changes nothing"
r="$(groot new-data)"; printf 'KIB-SON-00000901\n' > "$r/mnt/data/supervisor/apps/data/$SLUG/ga-ssh-principal-label"
idjson "KIB-SON-00000901" > "$r/mnt/data/supervisor/apps/data/$SLUG/ga-identity.json"; gl "$r"
eq "$r/p" "RV1109SERIAL0001 KIB-SON-00000901 " "the same label in ga_manager's /data is applied (identity at the default path)"
r="$(groot new-data-addons addons)"; printf 'KIB-SON-00000901\n' > "$r/mnt/data/supervisor/addons/data/$SLUG/ga-ssh-principal-label"
idjson "KIB-SON-00000901" > "$r/mnt/data/supervisor/addons/data/$SLUG/ga-identity.json"; gl "$r"
eq "$r/p" "RV1109SERIAL0001 KIB-SON-00000901 " "same on the 1.5.x addons/ layout (resolver fallback)"
r="$(groot new-data-noid)"; printf 'KIB-SON-00000901\n' > "$r/mnt/data/supervisor/apps/data/$SLUG/ga-ssh-principal-label"; gl "$r"
eq "$r/p" "RV1109SERIAL0001 " "default paths, no own identity anywhere → refused"
r="$(groot new-data-idforeign)"; printf 'KIB-SON-00000901\n' > "$r/mnt/data/supervisor/apps/data/$SLUG/ga-ssh-principal-label"
idjson "KIB-SON-00000955" > "$r/mnt/data/supervisor/apps/data/$SLUG/ga-identity.json"; gl "$r"
eq "$r/p" "RV1109SERIAL0001 " "default identity path is read: another device's label refused"
r="$(groot new-data-foreign)"; printf 'KIB-SON-00000901\n' > "$r/mnt/data/supervisor/apps/data/$SLUG/ga-ssh-principal-label"
printf 'KIB-SON-00000955' > "$r/mnt/data/ga-device-label"; gl "$r"
eq "$r/p" "RV1109SERIAL0001 " "default own-label path is read: another device's label refused"

echo
if (( ran < 58 )); then echo "${RED}FAIL${NC}  only $ran cases ran — expected at least 58"; exit 1; fi
if (( fails > 0 )); then echo "${RED}${fails} of ${ran} case(s) failed${NC}"; exit 1; fi
echo "${GRN}all ${ran} cases passed${NC}"
