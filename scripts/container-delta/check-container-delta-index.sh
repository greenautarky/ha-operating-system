#!/usr/bin/env bash
# check-container-delta-index.sh — the server-side self-check of a container-delta index: exactly
# the device-side checks 1-4 of the WP6 seam (signature, compatible, replay, index), plus the
# base check (5) when the base diff_ids are given, plus the publish rules a generator must keep
# (files present and hashed, the Q3 ratio rule). It is what make-container-delta-index.sh runs on
# its own output before it publishes, and what the fixture test runs on its red and green cases.
#
#   check-container-delta-index.sh --dir <dir with index.raucb + index.json> --keyring <cert.pem> \
#       --board <dsgw210|ihost> --arch <aarch64|armv7> --release <ga_release> [--base <name>=<diff_ids file>]... [--target-config <name>=<config blob file>]... [--allow-test-only]
#
# --base: the diff_ids of the image a device runs, one "sha256:..." per line; the delta of that name
# must have exactly these as from.diff_ids (the device matches by diff_ids, never by image id).
# --target-config: the config blob of the target image; sha256 of it must equal to.config_digest of that delta (the
# device checks the rebuilt config blob against to.config_digest, then rootfs.diff_ids against to.diff_ids, then every layer;
# manifest digests never match because the registry serves a docker schema2 manifest and the decoder writes OCI).
# Output: one line per check, "ok" or "FAIL <check>: <reason>"; the last line is
# "checked N checks, M failed". Exit 0 = all ok; 1 = a check failed; 2 = usage; 3 = nothing was checked.
#
# Needs: rauc (text output: the JSON output of rauc 1.13 omits the meta section), jq, sha256sum, awk.
# The expectations (board -> compatible, arch) are PINNED here, never read from the files under test.
# shellcheck disable=SC2015  # ok() and fail() only print and count; they cannot fail, so A && ok || fail is an if-else
set -uo pipefail
# GA_RAUC swaps the verifier: only in test mode (GA_CDX_TEST=1). A dir marked TEST-ONLY (written by a generator run with overrides)
# is refused unless --allow-test-only is given in test mode.
if [ -n "${GA_RAUC:-}" ] && [ "${GA_CDX_TEST:-}" != 1 ]; then echo "check-container-delta-index: GA_RAUC is set without GA_CDX_TEST=1: refused" >&2; exit 2; fi
RAUC="${GA_RAUC:-rauc}"
usage() { echo "usage: check-container-delta-index.sh --dir <dir> --keyring <cert.pem> --board <dsgw210|ihost> --arch <aarch64|armv7> --release <ga_release> [--base name=file]... [--target-config name=file]..." >&2; exit 2; }
DIR="" KEYRING="" BOARD="" ARCH="" REL="" BASES=() TCONF=() ALLOWT=0
while [ $# -gt 0 ]; do
  case "$1" in
    --dir) DIR="${2:-}"; shift 2 ;;       --keyring) KEYRING="${2:-}"; shift 2 ;;
    --board) BOARD="${2:-}"; shift 2 ;;   --arch) ARCH="${2:-}"; shift 2 ;;
    --release) REL="${2:-}"; shift 2 ;;   --base) BASES+=("${2:-}"); shift 2 ;;
    --target-config) TCONF+=("${2:-}"); shift 2 ;;
    --allow-test-only) ALLOWT=1; shift ;;
    *) usage ;;
  esac
done
[ -n "$DIR" ] && [ -n "$KEYRING" ] && [ -n "$BOARD" ] && [ -n "$ARCH" ] && [ -n "$REL" ] || usage
for t in jq sha256sum awk "$RAUC"; do command -v "$t" >/dev/null 2>&1 || { echo "check-container-delta-index: $t not found" >&2; exit 2; }; done
# rauc prints the manifest [meta.*] sections in `rauc info` from 1.10 on (1.8 signs bundles but prints no meta, so checks 3
# and 4 could not be made): an older rauc is refused, never skipped
RV="$("$RAUC" --version 2>/dev/null | awk '{ print $2; exit }' | sed 's/[^0-9.].*//')"
[ -n "$RV" ] && [ "$(printf '%s\n1.10\n' "$RV" | sort -V | head -1)" = "1.10" ] \
  || { echo "check-container-delta-index: rauc '$RV' is older than 1.10: its 'rauc info' prints no [meta.*] section, checks 3 and 4 are impossible" >&2; exit 2; }
# pinned: the board's architecture (what a device of that board runs)
case "$BOARD" in dsgw210) WANT_ARCH=aarch64 ;; ihost) WANT_ARCH=armv7 ;; *) echo "check-container-delta-index: unknown board '$BOARD'" >&2; exit 2 ;; esac
[ "$ARCH" = "$WANT_ARCH" ] || { echo "check-container-delta-index: board $BOARD runs $WANT_ARCH, not $ARCH" >&2; exit 2; }
WANT_COMPAT="haos-$BOARD-container-index"

n=0; bad=0
ok()   { n=$((n+1)); echo "ok   $1"; }
fail() { n=$((n+1)); bad=$((bad+1)); echo "FAIL $1: $2"; }
done_() { echo "checked $n checks, $bad failed"; [ "$n" -gt 0 ] || exit 3; [ "$bad" -eq 0 ] || exit 1; exit 0; }
sha() { sha256sum "$1" | awk '{ print $1 }'; }

RB="$DIR/index.raucb"; IJ="$DIR/index.json"
if [ -e "$DIR/TEST-ONLY" ]; then
  if [ "$ALLOWT" = 1 ] && [ "${GA_CDX_TEST:-}" = 1 ]; then ok "TEST-ONLY marker present, allowed by --allow-test-only in test mode (this output is NOT publishable)"
  else fail "TEST-ONLY" "the directory carries a TEST-ONLY marker: it was produced with overrides or fake tools and is never publishable"; done_; fi
fi
[ -f "$RB" ] || { fail "files" "$RB is missing"; done_; }
[ -f "$IJ" ] || { fail "files" "$IJ is missing"; done_; }
[ -f "$KEYRING" ] || { fail "keyring" "$KEYRING is missing"; done_; }

# 1. signature: RAUC verifies against the keyring; a refusal never skips the check
INFO="$("$RAUC" info --keyring="$KEYRING" "$RB" 2>&1)"; rc=$?
if [ "$rc" -ne 0 ]; then
  fail "1 signature" "rauc refuses index.raucb against the keyring (rc=$rc): $(echo "$INFO" | tail -1)"
  done_
fi
ok "1 signature: rauc verified index.raucb against the keyring"
meta() { printf '%s\n' "$INFO" | awk -v k="$1" '/^Metadata:/ { m = 1; next } m && /^  ga-container:/ { g = 1; next } m && g && /^    / { i = index($0, ":"); key = substr($0, 5, i - 5); if (key == k) { v = substr($0, i + 1); sub(/^ /, "", v); print v; exit } next } g && !/^    / { g = 0 }'; }
COMPAT="$(printf '%s\n' "$INFO" | sed -n "s/^Compatible: *'\(.*\)'$/\1/p" | head -1)"
M_SHA="$(meta index_sha256)"; M_REL="$(meta release)"; M_SCHEMA="$(meta schema)"

# 2. compatible: exactly haos-<board>-container-index (never the OS compatible)
if [ "$COMPAT" = "$WANT_COMPAT" ]; then ok "2 compatible is $WANT_COMPAT"
else fail "2 compatible" "is '$COMPAT', must be exactly '$WANT_COMPAT'"; fi

# 3. replay: meta.release is the release asked for, schema 1
if [ "$M_REL" = "$REL" ]; then ok "3 meta.release equals the requested release $REL"
else fail "3 replay" "meta.release is '$M_REL', the release asked for is '$REL'"; fi
if [ "$M_SCHEMA" = 1 ]; then ok "3 meta.schema is 1"; else fail "3 schema" "meta.schema is '$M_SCHEMA', must be 1"; fi

# 4. index: sha256 of index.json equals meta.index_sha256; release, board, arch are ours
if ! jq -e . "$IJ" >/dev/null 2>&1; then fail "4 index" "index.json is not valid JSON"; done_; fi
if [ -n "$M_SHA" ] && [ "$(sha "$IJ")" = "$M_SHA" ]; then ok "4 sha256(index.json) equals meta.index_sha256"
else fail "4 index" "sha256(index.json)=$(sha "$IJ") but meta.index_sha256='$M_SHA' (index.json changed after signing?)"; fi
j() { jq -r "$1" "$IJ"; }
[ "$(j '.release // ""')" = "$M_REL" ] && [ -n "$M_REL" ] && ok "4 index.json.release equals meta.release" \
  || fail "4 index" "index.json.release is '$(j '.release // ""')' but meta.release is '$M_REL'"
[ "$(j '.board // ""')" = "$BOARD" ] && ok "4 index.json.board is $BOARD" || fail "4 board" "index.json.board is '$(j '.board // ""')', this device is '$BOARD'"
[ "$(j '.arch // ""')" = "$ARCH" ] && ok "4 index.json.arch is $ARCH" || fail "4 arch" "index.json.arch is '$(j '.arch // ""')', this device is '$ARCH'"
[ "$(j '.schema // ""')" = 1 ] && ok "4 index.json.schema is 1" || fail "4 schema" "index.json.schema is '$(j '.schema // ""')', must be 1"

# the deltas: at least one, and every field of the seam schema present
CNT="$(j '(.deltas // []) | length')"
if [ "${CNT:-0}" -ge 1 ] 2>/dev/null; then ok "deltas: $CNT in the index"; else fail "deltas" "the index lists no delta (an empty index is never published)"; done_; fi
SCHEMA_BAD="$(jq -er '.deltas[] | . as $d
  | ([["name"],["image"],["file"],["sha256"],["size"],["delta_bytes"],["replaced_bytes"],["ratio"],["required_bytes"],
      ["from","tag"],["from","manifest_digest"],["from","diff_ids"],
      ["to","tag"],["to","manifest_digest"],["to","config_digest"],["to","registry_config_digest"],["to","registry_config_file"],["to","diff_ids"],["to","compressed_digests"],
      ["tool","name"],["tool","commit"],["tool","patch"]]
     | map(select(. as $p | ((try ($d | getpath($p)) catch null) as $v | $v == null or $v == "" or $v == [])) | join("."))) as $miss
  | select($miss | length > 0) | ($d.name // "?") + " lacks " + ($miss | join(", "))' "$IJ" 2>&1)"; SB_RC=$?
[ "$SB_RC" -le 4 ] || SCHEMA_BAD="${SCHEMA_BAD:-schema probe failed (jq rc $SB_RC)}"
[ "$SB_RC" -ne 4 ] || SCHEMA_BAD=""
[ -z "$SCHEMA_BAD" ] && ok "every delta carries every seam field (none null, empty string or empty list)" || fail "schema fields" "$SCHEMA_BAD"
BADCD="$(jq -r '.deltas[] | select(((.to.config_digest // "") | test("^sha256:[0-9a-f]{64}$") | not) or ((.to.registry_config_digest // "") | test("^sha256:[0-9a-f]{64}$") | not)) | .name' "$IJ")"
[ -z "$BADCD" ] && ok "to.config_digest and to.registry_config_digest are sha256:<64 hex> in every delta" || fail "config_digest format" "to.config_digest / to.registry_config_digest of '$BADCD' is not sha256:<64 hex>"
for b in "${TCONF[@]+"${TCONF[@]}"}"; do
  bn="${b%%=*}"; bf="${b#*=}"
  [ -f "$bf" ] || { fail "config_digest $bn" "config blob file $bf is missing"; continue; }
  have="$(jq -r --arg n "$bn" '[.deltas[] | select(.name == $n)][0] | if . == null then "NONE" else .to.config_digest end' "$IJ")"
  if [ "$have" = NONE ]; then fail "config_digest $bn" "the index has no delta named $bn"
  elif [ "$have" = "sha256:$(sha "$bf")" ]; then ok "config_digest $bn: sha256 of the target config blob equals to.config_digest"
  else fail "config_digest $bn" "to.config_digest is $have but the target config blob hashes to sha256:$(sha "$bf")"; fi
done

# 5. base: by diff_ids (only when the caller says which diff_ids the device runs)
for b in "${BASES[@]+"${BASES[@]}"}"; do
  bn="${b%%=*}"; bf="${b#*=}"
  [ -f "$bf" ] || { fail "5 base $bn" "diff_ids file $bf is missing"; continue; }
  have="$(jq -r --arg n "$bn" '[.deltas[] | select(.name == $n)][0] | if . == null then "NONE" else (.from.diff_ids | join(",")) end' "$IJ")"
  want="$(grep -v '^$' "$bf" | paste -sd, -)"
  if [ "$have" = NONE ]; then fail "5 base $bn" "the index has no delta named $bn"
  elif [ "$have" = "$want" ]; then ok "5 base $bn: from.diff_ids equal the diff_ids the device runs"
  else fail "5 base $bn" "from.diff_ids do not match the image the device runs (index: $have; device: $want)"; fi
done

# publish rules: Q3 ratio, files, hashes
while IFS=$'\t' read -r name file dsha size delta repl ratio req rcd rcf; do
  [ -n "$name" ] || continue
  if [ "$delta" -ge 0 ] 2>/dev/null && [ "$repl" -gt 0 ] 2>/dev/null && [ $((delta * 10)) -lt $((repl * 9)) ]; then
    ok "$name: delta_bytes $delta < 0.9 x replaced_bytes $repl (Q3)"
  else fail "$name Q3" "delta_bytes $delta >= 0.9 x replaced_bytes $repl: such a delta is not_worth and is never published as built"; fi
  if awk -v d="$delta" -v r="$repl" -v x="$ratio" 'BEGIN { exit !(r > 0 && (d / r - x < 0.0001) && (x - d / r < 0.0001)) }'; then ok "$name: ratio $ratio equals delta_bytes / replaced_bytes"
  else fail "$name ratio" "ratio $ratio is not delta_bytes $delta / replaced_bytes $repl"; fi
  # the seam formula: delta + rebuilt layers + 20 %
  if [ $((req * 10)) -ge $(((delta + repl) * 12)) ] 2>/dev/null; then ok "$name: required_bytes $req >= 1.2 x (delta + rebuilt layers)"
  else fail "$name required_bytes" "$req is below 1.2 x (delta_bytes + replaced_bytes) = $(((delta + repl) * 12 / 10))"; fi
  # the registry's own config blob: published file, exact bytes, its digest, its diff_ids = to.diff_ids
  case "$rcf" in */*|""|null) fail "$name registry_config_file" "'$rcf' is not a plain file name" ;;
    *) if [ ! -f "$DIR/$rcf" ]; then fail "$name registry_config_file" "$rcf is not in the release directory"
       else
         [ "sha256:$(sha "$DIR/$rcf")" = "$rcd" ] && ok "$name: sha256($rcf) equals to.registry_config_digest" || fail "$name registry_config_digest" "sha256($rcf) is sha256:$(sha "$DIR/$rcf"), the index says $rcd"
         [ "$(jq -c '.rootfs.diff_ids' "$DIR/$rcf" 2>/dev/null)" = "$(jq -c --arg n "$name" '[.deltas[] | select(.name == $n)][0].to.diff_ids' "$IJ")" ] && ok "$name: the registry config's rootfs.diff_ids equal to.diff_ids" || fail "$name registry_config diff_ids" "rootfs.diff_ids of $rcf differ from to.diff_ids"
       fi ;; esac
  case "$file" in */*|"") fail "$name file" "'$file' is not a plain file name"; continue ;; esac
  F="$DIR/$file"
  if [ ! -f "$F" ]; then fail "$name file" "$file is not in the release directory"; continue; fi
  [ "$(stat -c %s "$F")" = "$size" ] && ok "$name: $file has the size $size" || fail "$name size" "$file has $(stat -c %s "$F") bytes, the index says $size"
  [ "$(sha "$F")" = "$dsha" ] && ok "$name: sha256($file) equals the index" || fail "$name sha256" "sha256($file) is $(sha "$F"), the index says $dsha"
  if [ -f "$F.sha256" ] && [ "$(awk '{ print $1 }' "$F.sha256")" = "$dsha" ]; then ok "$name: sidecar $file.sha256 equals the index"
  else fail "$name sidecar" "$file.sha256 is missing or differs from the index"; fi
done < <(jq -r '.deltas[] | [.name, .file, .sha256, .size, .delta_bytes, .replaced_bytes, .ratio, .required_bytes, .to.registry_config_digest, .to.registry_config_file] | map(tostring) | @tsv' "$IJ")
done_
