#!/usr/bin/env bash
# =============================================================================
# selftest.sh — a declared hold may excuse a pin that is behind, and nothing else.
# =============================================================================
# WHY THIS EXISTS
# ---------------
# ga_build.sh runs scripts/check-images.sh with GA_SOURCE_DRIFT_STRICT=1, so a
# pin behind the newest published image fails the bake. On 2026-10-11 that was
# right for an accident and wrong for a decision: Thomas held ga_manager at
# 0.239.0 in BOSv1.5.0 while 0.248.0 was published, and the only escape was an
# environment variable that switches the whole check off for every add-on and
# leaves no trace in the repo.
#
# A hold is now DECLARED next to the pin ("hold": {"reason", "until"}). This
# suite proves the hold excuses exactly that drift and fails in every way a hold
# can rot: no reason, malformed date, expired, or open-ended (> 30 days).
#
# Runs the LIVE gate (scripts/check-images.sh), offline: a stub `skopeo` on PATH
# answers "image exists" and lists the tags given per case, stable.json is a
# local file, and the store is a git repo built on the spot.
set -uo pipefail
export GA_FETCH_DELAYS=""  # fixture addresses refuse on purpose: no retry, no waiting (tests/gates/fetch_retry owns the retry)
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"
GATE="$ROOT/scripts/check-images.sh"
RED=$'\033[0;31m'; GRN=$'\033[0;32m'; NC=$'\033[0m'
fails=0; ran=0
bad() { printf '  %sFAIL%s  %s\n' "$RED" "$NC" "$*"; fails=$((fails + 1)); }
ok()  { printf '  %sok%s    %s\n' "$GRN" "$NC" "$*"; }

[[ -x "$GATE" ]] || { echo "FATAL: $GATE missing or not executable"; exit 1; }
grep -q 'hold.reason' "$GATE" || { echo "FATAL: $GATE has no hold handling — extraction found nothing to test"; exit 1; }
command -v git >/dev/null 2>&1 || { echo "FATAL: git required"; exit 1; }
command -v jq  >/dev/null 2>&1 || { echo "FATAL: jq required"; exit 1; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/bin"
# skopeo stub: inspect always succeeds (images exist); list-tags prints $STUB_TAGS.
cat > "$WORK/bin/skopeo" <<'SH'
#!/bin/sh
case "$1" in
  list-tags) printf '{"Tags":[%s]}\n' "$STUB_TAGS" ;;
  *) exit 0 ;;
esac
SH
chmod +x "$WORK/bin/skopeo"

cat > "$WORK/stable.json" <<'JSON'
{"supervisor":"0","core":"0","cli":"0","dns":"0","audio":"0","multicast":"0",
 "observer":"0",
 "images":{"supervisor":"localhost:1/none-{arch}","core":"localhost:1/none-{arch}-{machine}",
           "cli":"localhost:1/none-{arch}","dns":"localhost:1/none-{arch}",
           "audio":"localhost:1/none-{arch}","multicast":"localhost:1/none-{arch}",
           "observer":"localhost:1/none-{arch}"}}
JSON

TODAY="2026-10-11"
make_pin() { # make_pin <version> <hold-json or "">
    mkdir -p "$WORK/repo/buildroot-external/package/hassio"
    local hold=""; [ -n "$2" ] && hold=", \"hold\": $2"
    cat > "$WORK/repo/buildroot-external/package/hassio/addon-images.json" <<JSON
{ "addons": { "ga_manager": {
    "image": "ghcr.io/greenautarky/ga_manager-{arch}", "version": "$1"$hold } } }
JSON
}
make_store() { # store in lockstep with the pin, so only the drift verdict varies
    rm -rf "$WORK/store"; mkdir -p "$WORK/store/ga_manager"
    printf 'name: "GA Manager"\nversion: "%s"\nslug: "ga_manager"\nimage: ghcr.io/greenautarky/ga_manager-{arch}\n' "$1" \
        > "$WORK/store/ga_manager/config.yaml"
    git -C "$WORK/store" init -q -b main
    git -C "$WORK/store" -c user.email=t@e -c user.name=t add -A
    git -C "$WORK/store" -c user.email=t@e -c user.name=t commit -qm store
}
run_case() { # run_case <label> <pin> <tags> <hold-json> <expect-exit> <expect-regex>
    local label="$1" pin="$2" tags="$3" hold="$4" want_rc="$5" expect="$6" out rc
    make_pin "$pin" "$hold"; make_store "${STORE:-$pin}"
    ran=$((ran + 1))
    out="$(PATH="$WORK/bin:$PATH" STUB_TAGS="$tags" GA_TODAY="$TODAY" GA_SOURCE_DRIFT_STRICT=1 \
           REPO_ROOT="$WORK/repo" VIBE_ADDONS_REPO_URL="$WORK/store" VIBE_ADDONS_REPO_REF=main \
           "$GATE" "$WORK/stable.json" 2>&1)"; rc=$?
    if [ "$rc" != "$want_rc" ]; then
        bad "$label — exit $rc, expected $want_rc"; grep -aE 'ga_manager|HOLD|DRIFT|Held|ERROR' <<<"$out" | sed 's/^/          /' | head -6; return
    fi
    if ! grep -qE "$expect" <<<"$out"; then
        bad "$label — expected /$expect/"; grep -aE 'ga_manager|HOLD|DRIFT|Held' <<<"$out" | sed 's/^/          /' | head -6; return
    fi
    ok "$label"
}

T='"0.239.0","0.248.0"'
echo "== must PASS (a hold excuses exactly this drift) =="
run_case "pin == newest, no hold -> OK" \
    "0.248.0" "$T" "" 0 'OK.*ga_manager pinned 0.248.0 == newest'
run_case "pin behind, valid hold -> HOLD, bake passes" \
    "0.239.0" "$T" '{"reason":"held for BOSv1.5.0 (Thomas 2026-10-11)","until":"2026-10-25"}' 0 'HOLD.*ga_manager.*held until 2026-10-25'
run_case "valid hold is counted in the summary" \
    "0.239.0" "$T" '{"reason":"r","until":"2026-10-11"}' 0 'Held: +1 '
run_case "hold on an up-to-date pin -> OK + note to remove it" \
    "0.248.0" "$T" '{"reason":"r","until":"2026-10-20"}' 0 'NOTE.*ga_manager carries a hold but is not behind'

echo "== must FAIL (drift without a valid hold is still drift) =="
run_case "pin behind, no hold -> DRIFT, bake fails" \
    "0.239.0" "$T" "" 1 'DRIFT.*ga_manager pinned 0.239.0 but 0.248.0'
run_case "hold without reason -> invalid, fails" \
    "0.239.0" "$T" '{"until":"2026-10-20"}' 1 'HOLD INVALID.*no reason'
run_case "hold with malformed date -> invalid, fails" \
    "0.239.0" "$T" '{"reason":"r","until":"next week"}' 1 'HOLD INVALID.*not YYYY-MM-DD'
run_case "expired hold -> invalid, fails" \
    "0.239.0" "$T" '{"reason":"r","until":"2026-10-10"}' 1 'HOLD INVALID.*expired on 2026-10-10'
run_case "open-ended hold (> 30 days) -> invalid, fails" \
    "0.239.0" "$T" '{"reason":"r","until":"2026-12-31"}' 1 'HOLD INVALID.*more than 30 days'

# Revision tags (upstream version + add-on revision, e.g. 2.12.1-11) used to be dropped by the tag filter, so the
# drift gate never examined such an add-on (Odoo #1616). Canary tags carry LETTERS after the dash and stay excluded.
R='"2.12.0","2.12.1-10","2.12.1-11","2.12.1-12"'
echo "== revision tags: must PASS =="
run_case "revision pin == newest revision -> OK" \
    "2.12.1-12" "$R" "" 0 'OK.*ga_manager pinned 2.12.1-12 == newest'
run_case "plain semver unchanged" \
    "0.248.0" "$T" "" 0 'OK.*ga_manager pinned 0.248.0 == newest'
run_case "revision pin behind but held -> HOLD" \
    "2.12.1-11" "$R" '{"reason":"r","until":"2026-10-20"}' 0 'HOLD.*ga_manager pinned 2.12.1-11, 2.12.1-12'
run_case "canary tags (-dev, -rc1, -ga.1) newer than the pin are not the newest release" \
    "2.12.1-12" "$R,\"2.12.1-13-dev\",\"2.12.2-rc1\",\"2.12.2-ga.1\"" "" 0 'OK.*ga_manager pinned 2.12.1-12 == newest'
echo "== revision tags: must FAIL =="
run_case "revision pin behind newest revision -> DRIFT" \
    "2.12.1-11" "$R" "" 1 'DRIFT.*ga_manager pinned 2.12.1-11 but 2.12.1-12'
run_case "pin 2.12.1 behind 2.12.1-12 -> DRIFT" \
    "2.12.1" "$R,\"2.12.1\"" "" 1 'DRIFT.*ga_manager pinned 2.12.1 but 2.12.1-12'

# The real BOSv1.6.1-rc3 case (2026-11-23): gm 0.277.12 published, rc3 freezes 0.277.11.
G='"0.277.11","0.277.12"'
run_case "rc3: gm 0.277.11 held while 0.277.12 is published -> HOLD, bake passes" \
    "0.277.11" "$G" '{"reason":"rc3 freezes gm 0.277.11; 0.277.12 goes to dev17/DUT2 first","until":"2026-11-05"}' 0 'HOLD.*ga_manager.*held until 2026-11-05'
run_case "rc3: the same pin WITHOUT the hold -> DRIFT, bake fails" \
    "0.277.11" "$G" "" 1 'DRIFT.*ga_manager pinned 0.277.11 but 0.277.12'

# BOSv1.6.2-dev18 (2026-11-25): the pin is AHEAD of the store and BEHIND the newest publish, both on purpose.
D='"0.277.11","0.277.14","0.278.0","0.279.0"'
H='{"reason":"one proof at a time","until":"2026-11-05"}'
A='{"reason":"DUT2 proof","until":"2026-11-05"}'
STORE=0.277.11 run_case "dev18: store_ahead AND hold -> HOLD, bake passes" \
    "0.277.14" "$D" "$H, \"store_ahead\": $A" 0 'HOLD.*ga_manager pinned 0.277.14, 0.279.0'
STORE=0.277.11 run_case "dev18: both -> the store deviation is declared too" \
    "0.277.14" "$D" "$H, \"store_ahead\": $A" 0 'AHEAD-OF-STORE.*ga_manager pinned 0.277.14'
STORE=0.277.11 run_case "dev18: hold only -> the store deviation fails" \
    "0.277.14" "$D" "$H" 1 'FAIL.*ga_manager version mismatch'
STORE=0.277.11 run_case "dev18: store_ahead only -> DRIFT fails" \
    "0.277.14" "$D" "{}, \"store_ahead\": $A" 1 'DRIFT.*ga_manager pinned 0.277.14 but 0.279.0'
STORE=0.277.11 run_case "dev18: both, hold expired -> fails" \
    "0.277.14" "$D" "{\"reason\":\"r\",\"until\":\"2026-10-10\"}, \"store_ahead\": $A" 1 'HOLD INVALID.*expired'

echo
echo "ran $ran, failed $fails"
[ "$ran" -gt 0 ] || { echo "FATAL: no case ran"; exit 1; }
[ "$fails" -eq 0 ]
