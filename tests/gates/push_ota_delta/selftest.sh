#!/usr/bin/env bash
# Self-test: push-ota.sh --server --delta (WP2 part 1, ADR-0056, Odoo #2176).
# Drives the LIVE scripts/push-ota.sh (override PUSH_OTA=<path> for red proofs) for
# real - not --dry-run - against a fake OTA server: PUSH_OTA_SSH / PUSH_OTA_SCP point at
# shims that run the remote commands in a local directory tree, with injectable faults.
# Expected values are pinned constants, never read from the script.
# What must hold:
#   - the delta is staged next to the full bundle, file first / sidecar last, under its own name;
#   - ANY delta failure leaves the full bundle + its sidecar byte-identical, leaves no temp files
#     and no half delta, still exits 0 (loud: WARNING + DELTA_STATUS=failed), and 4 only with
#     PUSH_OTA_DELTA_STRICT=1;
#   - --delta without a per-rc slot or outside --server is refused before anything is uploaded.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
PUSH="${PUSH_OTA:-$HERE/../../../scripts/push-ota.sh}"
[[ -f "$PUSH" ]] || { echo "ERROR: $PUSH not found" >&2; exit 2; }
command -v mksquashfs >/dev/null && command -v unsquashfs >/dev/null || { echo "ERROR: squashfs-tools missing - nothing proven" >&2; exit 2; }
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
pass=0 fail=0
ok()  { pass=$((pass+1)); echo "  ok    $1"; }
bad() { fail=$((fail+1)); echo "  FAIL  $1"; }
check() { if eval "$2"; then ok "$1"; else bad "$1  [$2]"; fi; }

mk() {  # <name> <compatible> <payload> -> bundle path (verity-shaped: squashfs with manifest.raucm)
  local d="$W/$1.d"; mkdir -p "$d"
  printf '[update]\ncompatible=%s\nversion=16.3.1.9\n' "$2" > "$d/manifest.raucm"; printf '%s' "$3" > "$d/payload"
  mksquashfs "$d" "$W/$1.raucb" -quiet -noappend -no-progress >/dev/null 2>&1
  echo "$W/$1.raucb"
}
FULL="$(mk full haos-ihost FULLPAYLOAD)"
DELTA_OK="$W/haos_ihost-16.3.1.9.delta-from-BOSv1.6.2.raucb"; cp "$(mk dl haos-ihost DELTAPAYLOAD)" "$DELTA_OK"
DELTA_DSGW="$W/haos_dsgw210-16.3.1.9.delta-from-BOSv1.6.2.raucb"; cp "$(mk dd haos-dsgw210 DELTAPAYLOAD)" "$DELTA_DSGW"
DELTA_BADNAME="$W/delta.raucb"; cp "$DELTA_OK" "$DELTA_BADNAME"
FULL_SHA="$(sha256sum "$FULL" | awk '{print $1}')"
DELTA_SHA="$(sha256sum "$DELTA_OK" | awk '{print $1}')"
SLOT_REL="16.3.1.9/BOSv1.6.3-rc4"
FN="haos_ihost-16.3.1.9.raucb"; DN="haos_ihost-16.3.1.9.delta-from-BOSv1.6.2.raucb"

cat > "$W/fake-ssh" <<'SH'
#!/bin/sh
# runs the remote command locally; FAKE_SSH_FAIL = substring of a command that "fails" (not run)
case "$1" in *"$FAKE_SSH_FAIL"*) [ -n "$FAKE_SSH_FAIL" ] && { echo "fake-ssh: injected failure" >&2; exit 1; } ;; esac
exec sh -c "$1"
SH
cat > "$W/fake-scp" <<'SH'
#!/bin/sh
# scp <src> <host>:<dst>; FAKE_SCP_FAIL / FAKE_SCP_CORRUPT = substring of the destination
dst="${2#*:}"
case "$dst" in *"$FAKE_SCP_FAIL"*) [ -n "$FAKE_SCP_FAIL" ] && { echo "fake-scp: injected failure" >&2; exit 1; } ;; esac
cp "$1" "$dst" || exit 1
case "$dst" in *"$FAKE_SCP_CORRUPT"*) [ -n "$FAKE_SCP_CORRUPT" ] && printf 'X' >> "$dst" ;; esac
exit 0
SH
chmod +x "$W/fake-ssh" "$W/fake-scp"

SRV=""; OUT=""; RC=0
run() {
  local envs=() a
  while [[ "$1" != -- ]]; do envs+=("$1"); shift; done; shift
  SRV="$W/srv.$RANDOM"; mkdir -p "$SRV"; : > "$W/gho"
  OUT="$(env "${envs[@]}" PUSH_OTA_SSH="$W/fake-ssh" PUSH_OTA_SCP="$W/fake-scp" OTA_SSH_HOST=h OTA_SERVER_PATH="$SRV" \
        GITHUB_OUTPUT="$W/gho" bash "$PUSH" --server --raucb "$FULL" --version 16.3.1.9 "$@" 2>&1)"; RC=$?
}
slot="\$SRV/$SLOT_REL"
full_intact() { [[ "$(sha256sum "$SRV/$SLOT_REL/$FN" 2>/dev/null | awk '{print $1}')" == "$FULL_SHA" ]] \
  && [[ "$(cat "$SRV/$SLOT_REL/$FN.sha256" 2>/dev/null)" == "$FULL_SHA  $FN" ]]; }
no_leftovers() { [[ -z "$(find "$SRV" -name '*.part*' -o -name '.*.part*' | head -1)" ]]; }
no_delta() { [[ ! -e "$SRV/$SLOT_REL/$DN" && ! -e "$SRV/$SLOT_REL/$DN.sha256" ]]; }
S=(--ga-release BOSv1.6.3-rc4)

echo "=== push-ota.sh --server --delta (real run, fake server) ==="
run -- "${S[@]}" --delta "$DELTA_OK"
check "PD-01 happy: exit 0, DELTA_STATUS=staged" '(( RC == 0 )) && grep -qx "DELTA_STATUS=staged" <<<"$OUT"'
check "PD-02 happy: full bundle + sidecar intact" full_intact
check "PD-03 happy: delta file == local, sidecar = '<sha>  <delta name>'" '[[ "$(sha256sum "$SRV/$SLOT_REL/$DN" | awk "{print \$1}")" == "$DELTA_SHA" && "$(cat "$SRV/$SLOT_REL/$DN.sha256")" == "$DELTA_SHA  $DN" ]]'
check "PD-04 happy: no temp files left" no_leftovers
check "PD-05 happy: \$GITHUB_OUTPUT carries delta_status=staged" 'grep -qx "delta_status=staged" "$W/gho"'

run FAKE_SCP_FAIL=delta-from -- "${S[@]}" --delta "$DELTA_OK"
check "PD-06 upload fails: exit 0, DELTA_STATUS=failed, WARNING" '(( RC == 0 )) && grep -qx "DELTA_STATUS=failed" <<<"$OUT" && grep -q "DELTA NOT STAGED" <<<"$OUT"'
check "PD-07 upload fails: full bundle + sidecar intact, no delta, no temp files" 'full_intact && no_delta && no_leftovers'
check "PD-08 upload fails: \$GITHUB_OUTPUT carries delta_status=failed" 'grep -qx "delta_status=failed" "$W/gho"'

run FAKE_SCP_CORRUPT=delta-from -- "${S[@]}" --delta "$DELTA_OK"
check "PD-09 corrupted in transit: failed, full intact, no delta, no temp files" '(( RC == 0 )) && grep -qx "DELTA_STATUS=failed" <<<"$OUT" && grep -q "sha mismatch" <<<"$OUT" && full_intact && no_delta && no_leftovers'

run "FAKE_SSH_FAIL=&& mv -f" -- "${S[@]}" --delta "$DELTA_OK"
check "PD-10 move into place fails: failed, full intact, no delta/sidecar, no temp files" '(( RC == 0 )) && grep -qx "DELTA_STATUS=failed" <<<"$OUT" && full_intact && no_delta && no_leftovers'

run PUSH_OTA_DELTA_STRICT=1 FAKE_SCP_FAIL=delta-from -- "${S[@]}" --delta "$DELTA_OK"
check "PD-11 strict + failed delta: exit 4, full bundle still staged and intact" '(( RC == 4 )) && full_intact && no_delta'
run PUSH_OTA_DELTA_STRICT=1 -- "${S[@]}" --delta "$DELTA_OK"
check "PD-12 strict + good delta: exit 0" '(( RC == 0 )) && grep -qx "DELTA_STATUS=staged" <<<"$OUT"'

run -- "${S[@]}" --delta "$DELTA_DSGW"
check "PD-13 delta of another board: failed, full intact, nothing of it staged" '(( RC == 0 )) && grep -qx "DELTA_STATUS=failed" <<<"$OUT" && full_intact && [[ -z "$(ls "$SRV/$SLOT_REL" | grep delta-from)" ]]'
run -- "${S[@]}" --delta "$DELTA_BADNAME"
check "PD-14 delta with a wrong file name: failed, full intact, no delta" '(( RC == 0 )) && grep -qx "DELTA_STATUS=failed" <<<"$OUT" && full_intact && [[ -z "$(ls "$SRV/$SLOT_REL" | grep -v "^$FN" | grep -v _archive)" ]]'
run -- "${S[@]}" --delta "$W/does-not-exist.raucb"
check "PD-15 missing delta file: failed, full intact" '(( RC == 0 )) && grep -qx "DELTA_STATUS=failed" <<<"$OUT" && full_intact'

run -- --delta "$DELTA_OK"
check "PD-16 --delta without --ga-release: refused (exit 1), nothing uploaded" '(( RC == 1 )) && grep -q "needs --ga-release" <<<"$OUT" && [[ -z "$(find "$SRV" -type f | head -1)" ]]'
OUT="$(bash "$PUSH" --device 1.2.3.4 --raucb "$FULL" --version 16.3.1.9 --delta "$DELTA_OK" 2>&1)"; RC=$?
check "PD-17 --delta with --device: refused" '(( RC == 1 )) && grep -q "works with --server only" <<<"$OUT"'

run -- "${S[@]}"
check "PD-18 no --delta: DELTA_STATUS=none, no delta file, full staged (an iHost run without a delta)" '(( RC == 0 )) && grep -qx "DELTA_STATUS=none" <<<"$OUT" && full_intact && no_delta'

# a second run into the same slot: the old full bundle is archived, the new one is complete, a failed delta does not touch it
run -- "${S[@]}" --delta "$DELTA_OK"; SRV1="$SRV"
OUT="$(env FAKE_SCP_FAIL=delta-from PUSH_OTA_SSH="$W/fake-ssh" PUSH_OTA_SCP="$W/fake-scp" OTA_SSH_HOST=h OTA_SERVER_PATH="$SRV1" bash "$PUSH" --server --raucb "$FULL" --version 16.3.1.9 "${S[@]}" --delta "$DELTA_OK" 2>&1)"; RC=$?; SRV="$SRV1"
check "PD-19 re-stage with a failing delta: full bundle complete + intact, previous full archived" '(( RC == 0 )) && full_intact && ls "$SRV/$SLOT_REL/_archive" | grep -q "^haos_ihost-16.3.1.9_pre-"'

echo
echo "${pass} ok, ${fail} failed"
(( pass + fail == 19 )) || { echo "ERROR: expected 19 checks, ran $((pass+fail))" >&2; exit 2; }
(( fail == 0 ))
